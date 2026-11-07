*> cobol/tokenizer-init.cob (program-id TOKENIZER-INIT, data prefix TK-)
*> Maps models/cobotron/tokenizer.bin through the M2 Platform wrapper, runs
*> the nine Validation_Checks in the fixed order before any table is
*> trusted, records the parsed header scalars and section offsets into the
*> EXTERNAL shared state, and releases the mapping on TK-UNLOAD. It never
*> copies a section into WORKING-STORAGE and never calls a library symbol
*> directly: PF-MAP-FILE / PF-UNMAP-FILE (the mapping) are the only bridges
*> out, and those live in cobol/platform.cob.
*>
*> Callers reach each operation by CALLing its ENTRY name:
*>   CALL "TK-LOAD"   USING TK-PATH-PTR TK-DIAG
*>   CALL "TK-UNLOAD"
*> TK-LOAD leaves a Result_Code in RETURN-CODE: TK-OK on success, TK-ERR-IO
*> if the file could not be mapped, TK-ERR-FORMAT on the first failing
*> check (with the check named in TK-DIAG). TK-UNLOAD returns TK-OK, or
*> TK-ERR-NOT-INIT when nothing is mapped.
*>
*> ---- Non-obvious COBOL features used here (one line each) ------------
*>  - An EXTERNAL record (TK-SHARED, in the copybook) is a single storage
*>    instance shared by every separately compiled program in the run unit
*>    that describes it identically; that is how a passing TK-LOAD "passes"
*>    the mapping and parsed header to TOKENIZER-ENCODE/-DECODE/-CHAT
*>    without an argument on every call.
*>  - 78 is a compile-time named constant with no storage (the Result_Code
*>    and buffer-bound names come from the copybook as 78 items).
*>  - The header and section fields are read through native usages
*>    (BINARY-LONG for u32, BINARY-DOUBLE UNSIGNED for u64, PIC X(n) for
*>    bytes); a PIC 9 COMP / BINARY field would be big-endian and byte-swap
*>    the little-endian file values, so it is never laid over a file field.
*>  - Every section is read by pointing a LINKAGE overlay at the mapping
*>    with SET ADDRESS OF ... TO <pointer>, after advancing a scratch
*>    USAGE POINTER with SET ... UP BY <u64 offset>; a LINKAGE item
*>    allocates no storage, so no byte of a section is copied out.
*>  - The adjacent-token comparison in the sorted_index_order check uses
*>    reference modification ITEM(1:n) over the shorter length and then
*>    compares the two lengths, because comparing two different-length
*>    PIC X items directly makes COBOL space-pad the shorter one (0x20),
*>    which would misorder a token against its own prefix.
*>  - OCCURS ... DEPENDING ON over the mapped bytes (TK-MERGE-ENTRY,
*>    TK-CL-RANGE in the copybook) only bounds subscript checking; it
*>    allocates nothing because it is a LINKAGE overlay.
*>  - Every ENTRY ends with GOBACK and all helper paragraphs follow the
*>    last ENTRY; an ENTRY statement does not end the paragraph it sits in,
*>    so a helper placed before an ENTRY would run on into that ENTRY's
*>    body after its PERFORM (this crashed PF-MAP-FILE in M2).
*>  - The mmap length is a BINARY-DOUBLE UNSIGNED and PF-MAP-FILE passes it
*>    BY VALUE SIZE 8, because a file length can exceed the 32-bit range.
IDENTIFICATION DIVISION.
PROGRAM-ID. TOKENIZER-INIT.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- Validation scratch (program-private) --------------------------
01 TK-FAIL             PIC X VALUE "N".        *> "Y" once a check has failed
01 TK-MAGIC-WANT       PIC X(8) VALUE "COBOTTOK".
01 TK-SCRATCH-PTR      USAGE POINTER.          *> advanced to a section start
01 TK-I                BINARY-LONG.            *> section / class index
01 TK-SI               BINARY-LONG.            *> class section index (8..18)
01 TK-K                BINARY-LONG.            *> sorted-index position
01 TK-SEC-OFF          BINARY-DOUBLE UNSIGNED. *> a section offset
01 TK-SEC-END          BINARY-DOUBLE UNSIGNED. *> a section / token end
01 TK-EXP-LEN          BINARY-DOUBLE UNSIGNED. *> expected merge_table length
01 TK-ID-VAL           BINARY-LONG.            *> a Regular_Token id
01 TK-CUR-OFF          BINARY-DOUBLE UNSIGNED. *> current token byte offset
01 TK-CUR-LEN          BINARY-LONG.            *> current token byte length
01 TK-PREV-LEN         BINARY-LONG.            *> previous token byte length
01 TK-MIN-LEN          BINARY-LONG.            *> min(prev, cur) for the compare
01 TK-PREV-BYTES       PIC X(128).             *> previous token's bytes (copy)
01 TK-RANGE-COUNT      BINARY-LONG.            *> ranges in a class section
01 TK-RI               BINARY-LONG.            *> range index
01 TK-CP-START         BINARY-LONG.            *> range start code point
01 TK-CP-END           BINARY-LONG.            *> range end code point
01 TK-CP-PREV-END      BINARY-LONG.            *> previous range end

*> The 11 class/contraction section names, in fixed file order, for the
*> class_tables diagnostic.
01 TK-CLASS-NAMES.
   05 FILLER PIC X(20) VALUE "class_letter".
   05 FILLER PIC X(20) VALUE "class_number".
   05 FILLER PIC X(20) VALUE "class_whitespace".
   05 FILLER PIC X(20) VALUE "contraction_d".
   05 FILLER PIC X(20) VALUE "contraction_e".
   05 FILLER PIC X(20) VALUE "contraction_l".
   05 FILLER PIC X(20) VALUE "contraction_m".
   05 FILLER PIC X(20) VALUE "contraction_r".
   05 FILLER PIC X(20) VALUE "contraction_s".
   05 FILLER PIC X(20) VALUE "contraction_t".
   05 FILLER PIC X(20) VALUE "contraction_v".
01 TK-CLASS-NAME-TAB REDEFINES TK-CLASS-NAMES.
   05 TK-CLASS-NAME       PIC X(20) OCCURS 11.

*> ---- Shared state, result codes, overlays, argument records --------
*> This COPY contributes the shared WORKING-STORAGE items (78 result codes
*> and bounds, the TK-SHARED EXTERNAL record) and then opens the LINKAGE
*> SECTION with the entry-argument records and the mapped-file overlays.
*> Nothing may follow it in the DATA DIVISION.
   COPY "tokenizer.cpy".

PROCEDURE DIVISION.
*> Primary entry: unused by callers. Real CALLs arrive at the ENTRY points
*> below, so a CALL by the program-id just returns cleanly.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- TK-LOAD: map and validate the tokenizer file ------------------
ENTRY "TK-LOAD" USING TK-PATH-PTR TK-DIAG.
    MOVE SPACES TO TK-DIAG-CHECK
    MOVE SPACES TO TK-DIAG-SECTION
    MOVE -1 TO TK-DIAG-INDEX
    MOVE "N" TO TK-LOADED-FLAG
    *> Release a mapping left by a previous TK-LOAD (idempotent reload).
    IF TK-MAP-ACTIVE = "Y"
        PERFORM TK-DO-UNMAP
    END-IF
    *> Map the whole file. PF-MAP-FILE passes the length BY VALUE SIZE 8
    *> and leaves our outputs untouched on failure, so on its -1 we return
    *> TK-ERR-IO with no check run and nothing mapped (R1.1, R1.3).
    CALL "PF-MAP-FILE" USING TK-PATH-PTR TK-MAP-PTR TK-MAP-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE "N" TO TK-LOADED-FLAG
        MOVE "N" TO TK-MAP-ACTIVE
        MOVE TK-ERR-IO TO RETURN-CODE
        GOBACK
    END-IF
    MOVE "Y" TO TK-MAP-ACTIVE
    *> Lay the header overlay over the mapping start; all header reads go
    *> through it, copying no byte into WORKING-STORAGE (R1.2).
    SET ADDRESS OF TK-HEADER TO TK-MAP-PTR
    *> Run the nine checks in order; each guards its byte range against
    *> TK-MAP-LEN first, so a truncated file fails the first check whose
    *> bytes fall past the mapping, and no byte at/beyond TK-MAP-LEN is read.
    MOVE "N" TO TK-FAIL
    PERFORM TK-CHK-MAGIC
    PERFORM TK-CHK-FORMAT-VERSION
    PERFORM TK-CHK-HEADER-SIZE
    PERFORM TK-CHK-FILE-SIZE
    PERFORM TK-CHK-SECTION-BOUNDS
    PERFORM TK-CHK-SECTION-OVERLAP
    PERFORM TK-CHK-ENTRY-COUNTS
    PERFORM TK-CHK-SORTED-ORDER
    PERFORM TK-CHK-CLASS-TABLES
    *> A failed check: release the mapping, hand out nothing (R2.1).
    IF TK-FAIL = "Y"
        PERFORM TK-DO-UNMAP
        MOVE "N" TO TK-LOADED-FLAG
        MOVE TK-ERR-FORMAT TO RETURN-CODE
        GOBACK
    END-IF
    *> All nine passed: copy the header scalars and section offsets into
    *> TK-SHARED and mark loaded (R2.9, R3.5).
    PERFORM TK-POPULATE-SHARED
    MOVE "Y" TO TK-LOADED-FLAG
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ---- TK-UNLOAD: release the mapping --------------------------------
ENTRY "TK-UNLOAD".
    IF TK-MAP-ACTIVE NOT = "Y"
        MOVE TK-ERR-NOT-INIT TO RETURN-CODE
        GOBACK
    END-IF
    PERFORM TK-DO-UNMAP
    MOVE TK-OK TO RETURN-CODE
    GOBACK.

*> ==== Helper paragraphs (after all entries) =========================

*> ---- TK-DO-UNMAP: release the recorded mapping ---------------------
TK-DO-UNMAP.
    CALL "PF-UNMAP-FILE" USING TK-MAP-PTR TK-MAP-LEN
    END-CALL
    MOVE "N" TO TK-MAP-ACTIVE
    MOVE "N" TO TK-LOADED-FLAG.

*> ==== The nine Validation_Checks, in fixed order ====================
*> Each guards on TK-FAIL so once one check fails the rest are no-ops.

TK-CHK-MAGIC.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF TK-MAP-LEN < 8
        MOVE "Y" TO TK-FAIL
        MOVE "magic" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-MAGIC NOT = TK-MAGIC-WANT
        MOVE "Y" TO TK-FAIL
        MOVE "magic" TO TK-DIAG-CHECK
    END-IF.

TK-CHK-FORMAT-VERSION.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF TK-MAP-LEN < 12
        MOVE "Y" TO TK-FAIL
        MOVE "format_version" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-FORMAT-VERSION NOT = 1
        MOVE "Y" TO TK-FAIL
        MOVE "format_version" TO TK-DIAG-CHECK
    END-IF.

TK-CHK-HEADER-SIZE.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF TK-MAP-LEN < 24
        MOVE "Y" TO TK-FAIL
        MOVE "header_size" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-HEADER-SIZE NOT = 512
        MOVE "Y" TO TK-FAIL
        MOVE "header_size" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-MAP-LEN < 512
        MOVE "Y" TO TK-FAIL
        MOVE "header_size" TO TK-DIAG-CHECK
    END-IF.

TK-CHK-FILE-SIZE.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF TK-H-FILE-SIZE NOT = TK-MAP-LEN
        MOVE "Y" TO TK-FAIL
        MOVE "file_size" TO TK-DIAG-CHECK
    END-IF.

*> Every section offset >= 512, every end <= file_size, last ends exactly
*> at file_size; TK-DIAG-INDEX = first failing section (0-based).
TK-CHK-SECTION-BOUNDS.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    PERFORM VARYING TK-I FROM 1 BY 1
            UNTIL TK-I > 18 OR TK-FAIL = "Y"
        MOVE TK-H-SEC-OFFSET (TK-I) TO TK-SEC-OFF
        COMPUTE TK-SEC-END = TK-H-SEC-OFFSET (TK-I) + TK-H-SEC-LENGTH (TK-I)
        IF TK-SEC-OFF < 512
            MOVE "Y" TO TK-FAIL
            MOVE "section_bounds" TO TK-DIAG-CHECK
            COMPUTE TK-DIAG-INDEX = TK-I - 1
        ELSE
            IF TK-SEC-END > TK-H-FILE-SIZE
                MOVE "Y" TO TK-FAIL
                MOVE "section_bounds" TO TK-DIAG-CHECK
                COMPUTE TK-DIAG-INDEX = TK-I - 1
            ELSE
                IF TK-I = 18 AND TK-SEC-END NOT = TK-H-FILE-SIZE
                    MOVE "Y" TO TK-FAIL
                    MOVE "section_bounds" TO TK-DIAG-CHECK
                    MOVE 17 TO TK-DIAG-INDEX
                END-IF
            END-IF
        END-IF
    END-PERFORM.

*> Offsets non-decreasing and no section's end past the next section's
*> start; TK-DIAG-INDEX = the later section (0-based).
TK-CHK-SECTION-OVERLAP.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    PERFORM VARYING TK-I FROM 1 BY 1
            UNTIL TK-I > 17 OR TK-FAIL = "Y"
        IF TK-H-SEC-OFFSET (TK-I + 1) < TK-H-SEC-OFFSET (TK-I)
            MOVE "Y" TO TK-FAIL
            MOVE "section_overlap" TO TK-DIAG-CHECK
            MOVE TK-I TO TK-DIAG-INDEX
        ELSE
            COMPUTE TK-SEC-END =
                TK-H-SEC-OFFSET (TK-I) + TK-H-SEC-LENGTH (TK-I)
            IF TK-SEC-END > TK-H-SEC-OFFSET (TK-I + 1)
                MOVE "Y" TO TK-FAIL
                MOVE "section_overlap" TO TK-DIAG-CHECK
                MOVE TK-I TO TK-DIAG-INDEX
            END-IF
        END-IF
    END-PERFORM.

*> token/regular/special counts, max_token_bytes <= 128, and each
*> fixed-size section length equals entries x entry size.
TK-CHK-ENTRY-COUNTS.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF TK-H-TOKEN-COUNT NOT = 128256
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-REGULAR-COUNT NOT = 128000
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-SPECIAL-COUNT NOT = 256
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-MAX-TOKEN-BYTES > 128
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-SEC-LENGTH (1) NOT = 2052096
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-SEC-LENGTH (2) NOT = 512000
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-SEC-LENGTH (3) NOT = 1024
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    COMPUTE TK-EXP-LEN = 16 * TK-H-MERGE-COUNT
    IF TK-H-SEC-LENGTH (4) NOT = TK-EXP-LEN
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF TK-H-SEC-LENGTH (5) NOT = 6144
        MOVE "Y" TO TK-FAIL
        MOVE "entry_counts" TO TK-DIAG-CHECK
    END-IF.

*> Every adjacent Sorted_Index pair strictly increasing by unsigned
*> byte-wise order (shorter first on an equal prefix); TK-DIAG-INDEX =
*> first out-of-order position (0-based earlier element).
TK-CHK-SORTED-ORDER.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    SET TK-SCRATCH-PTR TO TK-MAP-PTR
    SET TK-SCRATCH-PTR UP BY TK-H-SEC-OFFSET (1)
    SET ADDRESS OF TK-ID-TABLE TO TK-SCRATCH-PTR
    SET TK-SCRATCH-PTR TO TK-MAP-PTR
    SET TK-SCRATCH-PTR UP BY TK-H-SEC-OFFSET (2)
    SET ADDRESS OF TK-SORTED-INDEX TO TK-SCRATCH-PTR
    MOVE 0 TO TK-PREV-LEN
    PERFORM VARYING TK-K FROM 1 BY 1
            UNTIL TK-K > 128000 OR TK-FAIL = "Y"
        MOVE TK-SORTED-ID (TK-K) TO TK-ID-VAL
        MOVE TK-ID-OFFSET (TK-ID-VAL + 1) TO TK-CUR-OFF
        MOVE TK-ID-LENGTH (TK-ID-VAL + 1) TO TK-CUR-LEN
        COMPUTE TK-SEC-END = TK-CUR-OFF + TK-CUR-LEN
        IF TK-SEC-END > TK-MAP-LEN
            MOVE "Y" TO TK-FAIL
            MOVE "sorted_index_order" TO TK-DIAG-CHECK
            COMPUTE TK-DIAG-INDEX = TK-K - 1
            EXIT PARAGRAPH
        END-IF
        SET TK-SCRATCH-PTR TO TK-MAP-PTR
        SET TK-SCRATCH-PTR UP BY TK-CUR-OFF
        SET ADDRESS OF TK-TOKEN TO TK-SCRATCH-PTR
        IF TK-K > 1
            PERFORM TK-CMP-PREV-CUR
        END-IF
        MOVE TK-TOKEN (1:TK-CUR-LEN) TO TK-PREV-BYTES (1:TK-CUR-LEN)
        MOVE TK-CUR-LEN TO TK-PREV-LEN
    END-PERFORM.

*> Compare the previous token (TK-PREV-BYTES/TK-PREV-LEN) with the current
*> (TK-TOKEN/TK-CUR-LEN); the previous must sort strictly before.
TK-CMP-PREV-CUR.
    IF TK-PREV-LEN < TK-CUR-LEN
        MOVE TK-PREV-LEN TO TK-MIN-LEN
    ELSE
        MOVE TK-CUR-LEN TO TK-MIN-LEN
    END-IF
    IF TK-PREV-BYTES (1:TK-MIN-LEN) < TK-TOKEN (1:TK-MIN-LEN)
        CONTINUE
    ELSE
        IF TK-PREV-BYTES (1:TK-MIN-LEN) > TK-TOKEN (1:TK-MIN-LEN)
            MOVE "Y" TO TK-FAIL
            MOVE "sorted_index_order" TO TK-DIAG-CHECK
            COMPUTE TK-DIAG-INDEX = TK-K - 2
        ELSE
            IF TK-PREV-LEN < TK-CUR-LEN
                CONTINUE
            ELSE
                MOVE "Y" TO TK-FAIL
                MOVE "sorted_index_order" TO TK-DIAG-CHECK
                COMPUTE TK-DIAG-INDEX = TK-K - 2
            END-IF
        END-IF
    END-IF.

*> Each of the 11 class/contraction sections present, and within each,
*> every range start <= end and start > previous end + 1 (no overlap or
*> touch); TK-DIAG-SECTION/TK-DIAG-INDEX = first offending section/range.
TK-CHK-CLASS-TABLES.
    IF TK-FAIL = "Y" EXIT PARAGRAPH END-IF
    PERFORM VARYING TK-I FROM 1 BY 1
            UNTIL TK-I > 11 OR TK-FAIL = "Y"
        COMPUTE TK-SI = TK-I + 7
        MOVE TK-H-SEC-OFFSET (TK-SI) TO TK-SEC-OFF
        COMPUTE TK-SEC-END = TK-SEC-OFF + 8
        IF TK-SEC-END > TK-MAP-LEN
            MOVE "Y" TO TK-FAIL
            MOVE "class_tables" TO TK-DIAG-CHECK
            MOVE TK-CLASS-NAME (TK-I) TO TK-DIAG-SECTION
            MOVE 0 TO TK-DIAG-INDEX
            EXIT PARAGRAPH
        END-IF
        SET TK-SCRATCH-PTR TO TK-MAP-PTR
        SET TK-SCRATCH-PTR UP BY TK-SEC-OFF
        SET ADDRESS OF TK-CLASS-SECTION TO TK-SCRATCH-PTR
        MOVE TK-CL-RANGE-COUNT TO TK-RANGE-COUNT
        COMPUTE TK-SEC-END = TK-SEC-OFF + 8 + 8 * TK-RANGE-COUNT
        IF TK-SEC-END > TK-MAP-LEN
            MOVE "Y" TO TK-FAIL
            MOVE "class_tables" TO TK-DIAG-CHECK
            MOVE TK-CLASS-NAME (TK-I) TO TK-DIAG-SECTION
            MOVE 0 TO TK-DIAG-INDEX
            EXIT PARAGRAPH
        END-IF
        MOVE -2 TO TK-CP-PREV-END
        PERFORM VARYING TK-RI FROM 1 BY 1
                UNTIL TK-RI > TK-RANGE-COUNT OR TK-FAIL = "Y"
            MOVE TK-CL-START (TK-RI) TO TK-CP-START
            MOVE TK-CL-END (TK-RI) TO TK-CP-END
            IF TK-CP-START > TK-CP-END
                MOVE "Y" TO TK-FAIL
                MOVE "class_tables" TO TK-DIAG-CHECK
                MOVE TK-CLASS-NAME (TK-I) TO TK-DIAG-SECTION
                COMPUTE TK-DIAG-INDEX = TK-RI - 1
            ELSE
                IF NOT (TK-CP-START > TK-CP-PREV-END + 1)
                    MOVE "Y" TO TK-FAIL
                    MOVE "class_tables" TO TK-DIAG-CHECK
                    MOVE TK-CLASS-NAME (TK-I) TO TK-DIAG-SECTION
                    COMPUTE TK-DIAG-INDEX = TK-RI - 1
                ELSE
                    MOVE TK-CP-END TO TK-CP-PREV-END
                END-IF
            END-IF
        END-PERFORM
    END-PERFORM.

*> ---- TK-POPULATE-SHARED: copy header scalars/offsets into TK-SHARED --
TK-POPULATE-SHARED.
    MOVE TK-H-MERGE-COUNT TO TK-MERGE-COUNT
    MOVE TK-H-IGNORE-MERGES TO TK-IGNORE-MERGES
    MOVE TK-H-MAX-TOKEN-BYTES TO TK-MAX-TOKEN-BYTES
    MOVE TK-H-BOS-ID TO TK-BOS-ID
    MOVE TK-H-EOS-ID TO TK-EOS-ID
    MOVE TK-H-START-HEADER-ID TO TK-START-HEADER-ID
    MOVE TK-H-END-HEADER-ID TO TK-END-HEADER-ID
    MOVE TK-H-EOT-ID TO TK-EOT-ID
    MOVE TK-H-SEC-OFFSET (1) TO TK-OFF-ID-TABLE
    MOVE TK-H-SEC-OFFSET (2) TO TK-OFF-SORTED
    MOVE TK-H-SEC-OFFSET (3) TO TK-OFF-BYTE-TABLE
    MOVE TK-H-SEC-OFFSET (4) TO TK-OFF-MERGE
    MOVE TK-H-SEC-OFFSET (5) TO TK-OFF-SPECIAL
    MOVE TK-H-SEC-OFFSET (6) TO TK-OFF-REGEX
    MOVE TK-H-SEC-OFFSET (7) TO TK-OFF-TOKEN-BYTES
    PERFORM VARYING TK-I FROM 1 BY 1 UNTIL TK-I > 11
        COMPUTE TK-SI = TK-I + 7
        MOVE TK-H-SEC-OFFSET (TK-SI) TO TK-OFF-CLASS (TK-I)
        MOVE TK-H-SEC-LENGTH (TK-SI) TO TK-LEN-CLASS (TK-I)
    END-PERFORM.
