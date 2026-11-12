*> cobol/weight-loader.cob (program-id WEIGHT-LOADER, data prefix WL-)
*> The Weight_Loader maps models/cobotron/weights.bin through the M2
*> Platform wrapper, validates it (checks 1-14 of the Weight_Reader order),
*> and hands out one USAGE POINTER per tensor laid over the mapped bytes.
*> It never copies a tensor into WORKING-STORAGE and never calls a library
*> symbol directly: PF-MAP-FILE / PF-UNMAP-FILE (the mapping) and, in the
*> query-projection test, BL-GEMV are the only bridges out, and those live
*> in the wrappers.
*>
*> Callers reach each operation by CALLing its ENTRY name:
*>   CALL "WL-LOAD"        USING WL-PATH-PTR WL-DIAG
*>   CALL "WL-TENSOR-PTR"  USING WL-TENSOR-NAME WL-TENSOR-POINTER
*>                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
*>   CALL "WL-UNMAP"
*>   CALL "WL-CHECKSUM-BUF" USING <buf-ptr> <out-A> <out-B>
*>   CALL "WL-HEADER-SCALARS" USING WL-SCALARS   (M5, additive)
*> Every operation leaves 0 in RETURN-CODE on success and -1 otherwise.
*>
*> ---- Task 4.1 scope -------------------------------------------------
*> This revision delivers the loader skeleton (the three operation entries
*> as stubs), the header/directory LINKAGE overlays, the WL-PARSED working
*> state, and a fully working Header_Checksum over a caller-supplied
*> buffer (the WL-CHECKSUM-BUF entry the checksum property test drives).
*> WL-LOAD validation / map / unmap (task 4.3) and the WL-TENSOR-PTR
*> positive path (task 4.4) fill in the stub bodies in later tasks.
*>
*> ---- Non-obvious COBOL features used here --------------------------
*>  - This program is NOT declared INITIAL, so GnuCOBOL keeps its
*>    WORKING-STORAGE between calls. That persistence is what will let the
*>    mapping pointer (WL-MAP-PTR), length (WL-MAP-LEN) and parsed
*>    directory (WL-PARSED) survive from a WL-LOAD to a later
*>    WL-TENSOR-PTR / WL-UNMAP; an INITIAL program would reset them.
*>  - The header and directory fields use native usages (BINARY-LONG,
*>    BINARY-DOUBLE UNSIGNED, COMP-2, PIC X(n)) so the little-endian file
*>    fields read directly on x86-64. A PIC 9(n) COMP / BINARY field would
*>    be stored big-endian and would byte-swap the value, so it is never
*>    laid over a file field.
*>  - WL-H-CHECKSUM is read two ways: as the whole 8-byte u64, and through
*>    a REDEFINES split into WL-H-CK-LOW / WL-H-CK-HIGH (two BINARY-LONG,
*>    low half first because the file is little-endian) so the computed A
*>    (low) and B (high) compare without forming the packed 64-bit number.
*>    REDEFINES gives a second description of the same storage.
*>  - FUNCTION ORD(ch) returns the 1-based position of a character in the
*>    collating sequence, so ORD(byte) - 1 is the byte value 0..255.
*>  - The checksum sums WL-CK-A / WL-CK-B are BINARY-DOUBLE (signed 64-bit);
*>    every intermediate stays below 2^32, so ON SIZE ERROR can never fire
*>    and only add / compare / subtract are used (no multiply or divide).
*>  - Every ENTRY ends with GOBACK and ALL helper paragraphs
*>    (WL-COMPUTE-CHECKSUM, WL-DO-UNMAP, WL-ADDRESS-ENTRY, the WL-CHK-*
*>    checks, WL-POPULATE-PARSED) come after the last ENTRY. An ENTRY
*>    statement does not end the paragraph it sits in, so a helper placed
*>    before an ENTRY would, after its PERFORM, run on into that ENTRY's
*>    body; kept after every ENTRY, each PERFORM returns correctly.
*>    (Violating this crashed PF-MAP-FILE in M2.)
IDENTIFICATION DIVISION.
PROGRAM-ID. WEIGHT-LOADER.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- Persisted loader state (survives between calls) ---------------
01 WL-LOADED-FLAG      PIC X VALUE "N".        *> "Y" after a passing WL-LOAD
01 WL-MAP-ACTIVE       PIC X VALUE "N".        *> "Y" while a mapping is held
01 WL-MAP-PTR          USAGE POINTER.          *> mapping start from PF-MAP-FILE
01 WL-MAP-LEN          BINARY-DOUBLE UNSIGNED. *> mapped byte length

*> ---- Validation scratch (task 4.3) ---------------------------------
01 WL-FAIL             PIC X VALUE "N".        *> "Y" once a check has failed
01 WL-MAGIC-WANT       PIC X(8) VALUE "COBOTWGT".
01 WL-ENTRY-IDX        BINARY-LONG.            *> 1-based directory index
01 WL-ENTRY-BYTE-OFF   BINARY-LONG.            *> 512 + (idx-1)*128
01 WL-DIR-PTR          USAGE POINTER.          *> address of the current entry
01 WL-DIR-END          BINARY-DOUBLE UNSIGNED. *> dir_offset + 146*128 = 19200
01 WL-EXP-BYTES        BINARY-DOUBLE UNSIGNED. *> expected tensor byte_length
01 WL-ENTRY-END        BINARY-DOUBLE UNSIGNED. *> data_offset + byte_length
01 WL-PREV-OFFSET      BINARY-DOUBLE UNSIGNED. *> previous entry data_offset
01 WL-PREV-END         BINARY-DOUBLE UNSIGNED. *> previous entry end
01 WL-LAST-END         BINARY-DOUBLE UNSIGNED. *> last entry end (bounds check)

*> ---- Tensor-pointer lookup scratch (task 4.4) ----------------------
01 WL-TP-LEN           BINARY-LONG.            *> trimmed length of the name
01 WL-TP-I             BINARY-LONG.            *> name-scan / entry index
01 WL-TP-FOUND         PIC X VALUE "N".        *> "Y" once an entry matched

*> ---- Header_Checksum scratch ---------------------------------------
01 WL-CK-A             BINARY-DOUBLE.          *> checksum sum A
01 WL-CK-B             BINARY-DOUBLE.          *> checksum sum B
01 WL-BYTE-VAL         BINARY-DOUBLE.          *> one covered byte, 0..255
01 WL-I                BINARY-LONG.            *> covered-range index 1..19200
01 WL-CK-MODULUS       BINARY-DOUBLE VALUE 2147483647.  *> P = 2^31 - 1

*> ---- Parsed directory (filled by a passing WL-LOAD, task 4.3) ------
01 WL-PARSED.
   05 WL-P-ENTRY OCCURS 146 TIMES.
      10 WL-P-NAME        PIC X(64).
      10 WL-P-NDIM        BINARY-LONG.
      10 WL-P-DIM0        BINARY-DOUBLE UNSIGNED.
      10 WL-P-DIM1        BINARY-DOUBLE UNSIGNED.
      10 WL-P-DATA-OFFSET BINARY-DOUBLE UNSIGNED.

*> ---- Expected Architecture_Constants (architecture check, task 4.3) -
   COPY "architecture.cpy".

*> ---- Expected Canonical_Order table (canonical_order check, 4.3) ---
   COPY "canonical-order.cpy".

LINKAGE SECTION.
*> ---- Load_Operation parameters -------------------------------------
01 WL-PATH-PTR          USAGE POINTER.
01 WL-DIAG.
   05 WL-DIAG-CHECK     PIC X(16).
   05 WL-DIAG-INDEX     BINARY-LONG.
   05 WL-DIAG-CONST     PIC X(24).
   05 WL-DIAG-STORED    BINARY-DOUBLE UNSIGNED.
   05 WL-DIAG-COMPUTED  BINARY-DOUBLE UNSIGNED.

*> ---- Tensor_Pointer_Operation parameters ---------------------------
01 WL-TENSOR-NAME       PIC X(64).
01 WL-TENSOR-POINTER    USAGE POINTER.
01 WL-TENSOR-DIM0       BINARY-LONG.
01 WL-TENSOR-DIM1       BINARY-LONG.

*> ---- Checksum_Over_Buffer parameters -------------------------------
*> WL-CB-PTR : in  - address of a 19,200-byte buffer to checksum.
*> WL-CB-LOW : out - the A half of the Header_Checksum.
*> WL-CB-HIGH: out - the B half of the Header_Checksum.
01 WL-CB-PTR            USAGE POINTER.
01 WL-CB-LOW            BINARY-DOUBLE UNSIGNED.
01 WL-CB-HIGH           BINARY-DOUBLE UNSIGNED.

*> ---- Header_Scalars accessor parameter (M5, additive) --------------
*> WL-SCALARS: out - the six validated header scalars the forward pass
*> reads via WL-HEADER-SCALARS. The caller-side description lives in
*> cobol/copy/weight-loader.cpy; this LINKAGE description must match its
*> layout byte for byte (five COMP-2 f64 then one BINARY-LONG i32 = 44
*> bytes), since CALL ... USING passes the record BY REFERENCE.
01 WL-SCALARS.
   05 WL-S-RMS-NORM-EPS    COMP-2.
   05 WL-S-ROPE-THETA      COMP-2.
   05 WL-S-ROPE-FACTOR     COMP-2.
   05 WL-S-ROPE-LOW-FREQ   COMP-2.
   05 WL-S-ROPE-HIGH-FREQ  COMP-2.
   05 WL-S-ROPE-ORIG-MAX   BINARY-LONG.

*> ---- Header overlay (laid over the mapping start) ------------------
*> Field offsets are those of docs/weight-format.md; native usages read
*> the little-endian file fields directly on x86-64.
01 WL-HEADER.
   05 WL-H-MAGIC            PIC X(8).                 *> 0   bytes[8]
   05 WL-H-FORMAT-VERSION   BINARY-LONG.              *> 8   i32
   05 WL-H-DTYPE-CODE       BINARY-LONG.              *> 12  i32
   05 WL-H-HEADER-SIZE      BINARY-DOUBLE UNSIGNED.   *> 16  u64
   05 WL-H-DIR-OFFSET       BINARY-DOUBLE UNSIGNED.   *> 24  u64
   05 WL-H-DIR-ENTRY-SIZE   BINARY-DOUBLE UNSIGNED.   *> 32  u64
   05 WL-H-TENSOR-COUNT     BINARY-DOUBLE UNSIGNED.   *> 40  u64
   05 WL-H-DATA-OFFSET      BINARY-DOUBLE UNSIGNED.   *> 48  u64
   05 WL-H-FILE-SIZE        BINARY-DOUBLE UNSIGNED.   *> 56  u64
   05 WL-H-CHECKSUM         BINARY-DOUBLE UNSIGNED.   *> 64  u64 (stored value)
   05 WL-H-CHECKSUM-SPLIT REDEFINES WL-H-CHECKSUM.    *> 64  split halves
      10 WL-H-CK-LOW        BINARY-LONG.              *>   low 4 bytes  = A
      10 WL-H-CK-HIGH       BINARY-LONG.              *>   high 4 bytes = B
   05 WL-H-TIED-EMBEDDINGS  BINARY-LONG.              *> 72  i32
   05 WL-H-HIDDEN-SIZE      BINARY-LONG.              *> 76  i32
   05 WL-H-NUM-LAYERS       BINARY-LONG.              *> 80  i32
   05 WL-H-NUM-HEADS        BINARY-LONG.              *> 84  i32
   05 WL-H-NUM-KV-HEADS     BINARY-LONG.              *> 88  i32
   05 WL-H-HEAD-DIM         BINARY-LONG.              *> 92  i32
   05 WL-H-INTERMEDIATE     BINARY-LONG.              *> 96  i32
   05 WL-H-VOCAB-SIZE       BINARY-LONG.              *> 100 i32
   05 WL-H-HIDDEN-ACT-CODE  BINARY-LONG.              *> 104 i32
   05 WL-H-ROPE-TYPE-CODE   BINARY-LONG.              *> 108 i32
   05 WL-H-ROPE-ORIG-MAX    BINARY-LONG.              *> 112 i32
   05 WL-H-BOS-ID           BINARY-LONG.              *> 116 i32
   05 WL-H-EOS-ID           BINARY-LONG.              *> 120 i32
   05 WL-H-START-HEADER-ID  BINARY-LONG.              *> 124 i32
   05 WL-H-END-HEADER-ID    BINARY-LONG.              *> 128 i32
   05 WL-H-EOT-ID           BINARY-LONG.              *> 132 i32
   05 WL-H-RMS-NORM-EPS     COMP-2.                   *> 136 f64
   05 WL-H-RMS-NORM-EPS-X REDEFINES WL-H-RMS-NORM-EPS PIC X(8).
   05 WL-H-ROPE-THETA       COMP-2.                   *> 144 f64
   05 WL-H-ROPE-THETA-X   REDEFINES WL-H-ROPE-THETA   PIC X(8).
   05 WL-H-ROPE-FACTOR      COMP-2.                   *> 152 f64
   05 WL-H-ROPE-FACTOR-X  REDEFINES WL-H-ROPE-FACTOR  PIC X(8).
   05 WL-H-ROPE-LOW-FREQ    COMP-2.                   *> 160 f64
   05 WL-H-ROPE-LOW-FREQ-X REDEFINES WL-H-ROPE-LOW-FREQ PIC X(8).
   05 WL-H-ROPE-HIGH-FREQ   COMP-2.                   *> 168 f64
   05 WL-H-ROPE-HIGH-FREQ-X REDEFINES WL-H-ROPE-HIGH-FREQ PIC X(8).
   05 WL-H-SOURCE-SHA256    PIC X(32).                *> 176 bytes[32]
   05 WL-H-PAYLOAD-SHA256   PIC X(32).                *> 208 bytes[32]
   05 WL-H-RESERVED         PIC X(272).               *> 240 bytes[272]
*> The PIC X(8) bit-compare views of the five f64 header fields (for the
*> architecture check against architecture.cpy) are added with that check
*> in task 4.3; they are intentionally omitted from this skeleton.

*> ---- Directory entry overlay (laid over mapping + 512 + 128*i) -----
01 WL-DIR-ENTRY.
   05 WL-D-NAME             PIC X(64).                *> 0   bytes[64]
   05 WL-D-NDIM             BINARY-LONG.              *> 64  i32
   05 WL-D-RESERVED0        PIC X(4).                 *> 68  bytes[4]
   05 WL-D-DIM0             BINARY-DOUBLE UNSIGNED.   *> 72  u64
   05 WL-D-DIM1             BINARY-DOUBLE UNSIGNED.   *> 80  u64
   05 WL-D-DIM2             BINARY-DOUBLE UNSIGNED.   *> 88  u64
   05 WL-D-DIM3             BINARY-DOUBLE UNSIGNED.   *> 96  u64
   05 WL-D-DATA-OFFSET      BINARY-DOUBLE UNSIGNED.   *> 104 u64
   05 WL-D-BYTE-LENGTH      BINARY-DOUBLE UNSIGNED.   *> 112 u64
   05 WL-D-RESERVED1        PIC X(8).                 *> 120 bytes[8]

*> ---- Covered-range window for the Header_Checksum ------------------
*> The contiguous 19,200 header-and-directory bytes, laid either over the
*> mapping start (WL-LOAD check 8, task 4.3) or over a caller buffer
*> (WL-CHECKSUM-BUF).
01 WL-COVERED            PIC X(19200).

PROCEDURE DIVISION.
*> Primary entry: unused by callers. Real CALLs arrive at the ENTRY points
*> below, so a CALL by the program-id just returns cleanly.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- WL-LOAD: validate and map the weight file ---------------------
*> Releases any prior mapping (idempotent reload), maps the file through the
*> M2 Platform wrapper, runs checks 1-14 in Weight_Reader order and stops at
*> the first failure, and on all passing parses the directory into WL-PARSED.
*> On any failure the mapping is released and no tensor pointer is available.
ENTRY "WL-LOAD" USING WL-PATH-PTR WL-DIAG.
    *> Clear the loaded state and diagnostics.
    MOVE "N" TO WL-LOADED-FLAG
    MOVE SPACES TO WL-DIAG-CHECK
    MOVE -1 TO WL-DIAG-INDEX
    MOVE SPACES TO WL-DIAG-CONST
    MOVE 0 TO WL-DIAG-STORED
    MOVE 0 TO WL-DIAG-COMPUTED
    *> Release a mapping left by a previous WL-LOAD (idempotent reload).
    IF WL-MAP-ACTIVE = "Y"
        PERFORM WL-DO-UNMAP
    END-IF
    *> Map the whole file. PF-MAP-FILE passes the length BY VALUE SIZE 8, so
    *> the 4.9 GB file is mapped in full; it leaves our outputs untouched on
    *> failure, so on its -1 we return with WORKING-STORAGE unchanged and no
    *> check run (R1.1, R1.3).
    CALL "PF-MAP-FILE" USING WL-PATH-PTR WL-MAP-PTR WL-MAP-LEN
    END-CALL
    IF RETURN-CODE NOT = 0
        MOVE "N" TO WL-LOADED-FLAG
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE "Y" TO WL-MAP-ACTIVE
    *> Lay the header overlay over the mapping start; all header reads below
    *> go through it, never copying any byte into WORKING-STORAGE (R1.2).
    SET ADDRESS OF WL-HEADER TO WL-MAP-PTR
    *> Run the 14 checks in order; each guards its byte range against
    *> WL-MAP-LEN and sets WL-FAIL + WL-DIAG on the first failure.
    MOVE "N" TO WL-FAIL
    PERFORM WL-CHK-MAGIC
    PERFORM WL-CHK-FORMAT-VERSION
    PERFORM WL-CHK-HEADER-SIZE
    PERFORM WL-CHK-DTYPE
    PERFORM WL-CHK-TENSOR-COUNT
    PERFORM WL-CHK-DIRECTORY-LAYOUT
    PERFORM WL-CHK-FILE-SIZE
    PERFORM WL-CHK-HEADER-CHECKSUM
    PERFORM WL-CHK-ARCHITECTURE
    PERFORM WL-CHK-CANONICAL-ORDER
    PERFORM WL-CHK-ALIGNMENT
    PERFORM WL-CHK-BYTE-LENGTH
    PERFORM WL-CHK-OVERLAP
    PERFORM WL-CHK-BOUNDS
    *> A failed check: release the mapping and hand out nothing (R2, R7).
    IF WL-FAIL = "Y"
        PERFORM WL-DO-UNMAP
        MOVE "N" TO WL-LOADED-FLAG
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> All 14 passed: parse the directory into WL-PARSED and mark loaded.
    PERFORM WL-POPULATE-PARSED
    MOVE "Y" TO WL-LOADED-FLAG
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- WL-TENSOR-PTR: hand out a tensor pointer ----------------------
*> On a byte-for-byte, case-sensitive match of the trimmed WL-TENSOR-NAME
*> against a parsed-directory name, returns a pointer to the first byte of
*> the tensor (mapping start + the entry's data_offset), the reported dims,
*> and Result_Code 0. On no match (including an empty name) or before a
*> successful WL-LOAD, returns a NULL pointer, zero dims, and -1 (R6.5,
*> R6.6). The pointer stays valid for direct reads while the mapping lives
*> (R6.2): it is an address inside the still-mapped file, not a copy.
ENTRY "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                           WL-TENSOR-DIM0 WL-TENSOR-DIM1.
    *> Default to a miss; the positive path overwrites these on a match.
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    MOVE -1 TO RETURN-CODE
    *> No pointer before a successful load (R6.6).
    IF WL-LOADED-FLAG NOT = "Y"
        GOBACK
    END-IF
    *> Length of the trimmed (space-padded) caller name: the position of
    *> its last non-space byte, scanning down from 64. An all-space name
    *> leaves WL-TP-LEN 0 and is treated as an empty name (a miss, R6.5).
    MOVE 0 TO WL-TP-LEN
    PERFORM VARYING WL-TP-I FROM 64 BY -1
            UNTIL WL-TP-I < 1 OR WL-TP-LEN > 0
        IF WL-TENSOR-NAME (WL-TP-I:1) NOT = SPACE
            MOVE WL-TP-I TO WL-TP-LEN
        END-IF
    END-PERFORM
    IF WL-TP-LEN = 0
        GOBACK
    END-IF
    *> Match against the parsed directory. A parsed name is 64 bytes of
    *> text then LOW-VALUES (NUL) padding from the file, whereas the caller
    *> name is text then spaces, so the two paddings differ: an exact match
    *> is the first WL-TP-LEN bytes equal AND, when the name is shorter than
    *> 64 bytes, the parsed byte just past the text being LOW-VALUE. That
    *> pins the parsed name to exactly WL-TP-LEN characters, so a shorter
    *> caller name cannot match a longer tensor name on a shared prefix.
    MOVE "N" TO WL-TP-FOUND
    PERFORM VARYING WL-TP-I FROM 1 BY 1
            UNTIL WL-TP-I > 146 OR WL-TP-FOUND = "Y"
        IF WL-P-NAME (WL-TP-I) (1:WL-TP-LEN)
           = WL-TENSOR-NAME (1:WL-TP-LEN)
           AND (WL-TP-LEN = 64
                OR WL-P-NAME (WL-TP-I) (WL-TP-LEN + 1:1) = LOW-VALUE)
            MOVE "Y" TO WL-TP-FOUND
            *> Pointer = mapping start + data_offset. SET ptr UP BY advances
            *> a USAGE POINTER by a byte count; the count is held in a 64-bit
            *> BINARY-DOUBLE UNSIGNED because a tensor's data_offset exceeds
            *> the 32-bit range (the payload reaches ~4.9 billion bytes).
            SET WL-TENSOR-POINTER TO WL-MAP-PTR
            SET WL-TENSOR-POINTER UP BY WL-P-DATA-OFFSET (WL-TP-I)
            MOVE WL-P-DIM0 (WL-TP-I) TO WL-TENSOR-DIM0
            IF WL-P-NDIM (WL-TP-I) = 1
                MOVE 0 TO WL-TENSOR-DIM1
            ELSE
                MOVE WL-P-DIM1 (WL-TP-I) TO WL-TENSOR-DIM1
            END-IF
            MOVE 0 TO RETURN-CODE
        END-IF
    END-PERFORM
    GOBACK.

*> ---- WL-UNMAP: release the mapping ---------------------------------
*> Releases the recorded mapping via PF-UNMAP-FILE with the exact pointer
*> and length WL-LOAD recorded (R1.4). If nothing is mapped, reports -1 and
*> makes no PF-UNMAP-FILE call (R1.5).
ENTRY "WL-UNMAP".
    IF WL-MAP-ACTIVE NOT = "Y"
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    PERFORM WL-DO-UNMAP
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- WL-CHECKSUM-BUF: Header_Checksum over a caller buffer ----------
*> Lays the covered-range window over the caller's 19,200-byte buffer,
*> runs the checksum, and returns the A (low) and B (high) halves. Fully
*> working in task 4.1 so the checksum property test can drive it.
ENTRY "WL-CHECKSUM-BUF" USING WL-CB-PTR WL-CB-LOW WL-CB-HIGH.
    SET ADDRESS OF WL-COVERED TO WL-CB-PTR
    PERFORM WL-COMPUTE-CHECKSUM
    MOVE WL-CK-A TO WL-CB-LOW
    MOVE WL-CK-B TO WL-CB-HIGH
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- WL-HEADER-SCALARS: hand out the validated header scalars ------
*> An additional ENTRY is a second callable name in the SAME program that
*> shares this program's WORKING-STORAGE and the header overlay WL-LOAD
*> laid over the mapping, so it returns the six header fields the loader
*> already parsed and validated with no second read of the file. Before a
*> successful load (and after WL-UNMAP) WL-LOADED-FLAG is not "Y": it then
*> returns -1 and leaves WL-SCALARS untouched. Otherwise it copies the five
*> f64 rope/eps values (COMP-2 to COMP-2, a bit-for-bit double copy) and the
*> i32 original_max_position (BINARY-LONG) and returns 0. Like every ENTRY
*> it ends in GOBACK and sits before the helper paragraphs: an ENTRY does
*> not end the paragraph it precedes, so a helper placed ahead of it would
*> fall through into this body (the ordering whose violation crashed
*> PF-MAP-FILE in M2). This is a purely additive M5 accessor; the three M3
*> entries above and their behaviour are unchanged.
ENTRY "WL-HEADER-SCALARS" USING WL-SCALARS.
    IF WL-LOADED-FLAG NOT = "Y"
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE WL-H-RMS-NORM-EPS    TO WL-S-RMS-NORM-EPS
    MOVE WL-H-ROPE-THETA      TO WL-S-ROPE-THETA
    MOVE WL-H-ROPE-FACTOR     TO WL-S-ROPE-FACTOR
    MOVE WL-H-ROPE-LOW-FREQ   TO WL-S-ROPE-LOW-FREQ
    MOVE WL-H-ROPE-HIGH-FREQ  TO WL-S-ROPE-HIGH-FREQ
    MOVE WL-H-ROPE-ORIG-MAX   TO WL-S-ROPE-ORIG-MAX
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ==== Helper paragraphs (after all entries) =========================

*> ---- WL-COMPUTE-CHECKSUM -------------------------------------------
*> Header_Checksum over WL-COVERED (19,200 bytes), with bytes 64-71 and
*> 208-239 (1-based 65-72 and 209-240) read as zero: the two checksum
*> fields. Leaves A in WL-CK-A and B in WL-CK-B. Modulus P = 2^31 - 1,
*> add/compare/subtract only; every intermediate stays below 2^32.
*> Like every helper it sits after the last ENTRY (see the ENTRY note);
*> the WL-LOAD validation helpers follow it, none of them an ENTRY.
WL-COMPUTE-CHECKSUM.
    MOVE 1 TO WL-CK-A
    MOVE 0 TO WL-CK-B
    PERFORM VARYING WL-I FROM 1 BY 1 UNTIL WL-I > 19200
        IF (WL-I >= 65 AND WL-I <= 72)
           OR (WL-I >= 209 AND WL-I <= 240)
            MOVE 0 TO WL-BYTE-VAL
        ELSE
            COMPUTE WL-BYTE-VAL =
                FUNCTION ORD (WL-COVERED (WL-I:1)) - 1
        END-IF
        ADD WL-BYTE-VAL TO WL-CK-A
        IF WL-CK-A >= WL-CK-MODULUS
            SUBTRACT WL-CK-MODULUS FROM WL-CK-A
        END-IF
        ADD WL-CK-A TO WL-CK-B
        IF WL-CK-B >= WL-CK-MODULUS
            SUBTRACT WL-CK-MODULUS FROM WL-CK-B
        END-IF
    END-PERFORM.

*> ---- WL-DO-UNMAP: release the recorded mapping ---------------------
*> Calls the M2 Platform wrapper with the exact pointer/length WL-LOAD
*> recorded and clears the mapping/loaded flags. The byte length is a
*> BINARY-DOUBLE UNSIGNED because the weight file reaches 4.9 billion
*> bytes. Callers set RETURN-CODE themselves after this returns.
WL-DO-UNMAP.
    CALL "PF-UNMAP-FILE" USING WL-MAP-PTR WL-MAP-LEN
    END-CALL
    MOVE "N" TO WL-MAP-ACTIVE
    MOVE "N" TO WL-LOADED-FLAG.

*> ---- WL-ADDRESS-ENTRY: window WL-DIR-ENTRY over directory entry idx -
*> Lays the directory overlay over mapping + 512 + 128*(idx-1). The byte
*> offset stays within 19,200 so a BINARY-LONG holds it; SET ptr UP BY
*> advances the scratch pointer that many bytes without disturbing
*> WL-MAP-PTR (still needed to unmap).
WL-ADDRESS-ENTRY.
    COMPUTE WL-ENTRY-BYTE-OFF = 512 + (WL-ENTRY-IDX - 1) * 128
    SET WL-DIR-PTR TO WL-MAP-PTR
    SET WL-DIR-PTR UP BY WL-ENTRY-BYTE-OFF
    SET ADDRESS OF WL-DIR-ENTRY TO WL-DIR-PTR.

*> ==== The 14 Validation_Checks, in Weight_Reader order ==============
*> Each guards on WL-FAIL so once one check fails the rest are no-ops, and
*> each bounds its byte range against WL-MAP-LEN before reading so a
*> truncated file is refused at the first check whose bytes fall past the
*> mapping (no byte at or beyond WL-MAP-LEN is read).

WL-CHK-MAGIC.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF WL-MAP-LEN < 8
        MOVE "Y" TO WL-FAIL
        MOVE "magic" TO WL-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF WL-H-MAGIC NOT = WL-MAGIC-WANT
        MOVE "Y" TO WL-FAIL
        MOVE "magic" TO WL-DIAG-CHECK
    END-IF.

WL-CHK-FORMAT-VERSION.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF WL-MAP-LEN < 12
        MOVE "Y" TO WL-FAIL
        MOVE "format_version" TO WL-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF WL-H-FORMAT-VERSION NOT = 1
        MOVE "Y" TO WL-FAIL
        MOVE "format_version" TO WL-DIAG-CHECK
    END-IF.

WL-CHK-HEADER-SIZE.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF WL-MAP-LEN < 24
        MOVE "Y" TO WL-FAIL
        MOVE "header_size" TO WL-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF WL-H-HEADER-SIZE NOT = 512
        MOVE "Y" TO WL-FAIL
        MOVE "header_size" TO WL-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF WL-MAP-LEN < 512
        MOVE "Y" TO WL-FAIL
        MOVE "header_size" TO WL-DIAG-CHECK
    END-IF.

WL-CHK-DTYPE.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF WL-H-DTYPE-CODE NOT = 1
        MOVE "Y" TO WL-FAIL
        MOVE "dtype" TO WL-DIAG-CHECK
    END-IF.

WL-CHK-TENSOR-COUNT.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF WL-H-TENSOR-COUNT NOT = 146
        MOVE "Y" TO WL-FAIL
        MOVE "tensor_count" TO WL-DIAG-CHECK
    END-IF.

WL-CHK-DIRECTORY-LAYOUT.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF WL-H-DIR-OFFSET NOT = WL-H-HEADER-SIZE
        MOVE "Y" TO WL-FAIL
        MOVE "directory_layout" TO WL-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF WL-H-DIR-ENTRY-SIZE NOT = 128
        MOVE "Y" TO WL-FAIL
        MOVE "directory_layout" TO WL-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    IF FUNCTION MOD (WL-H-DATA-OFFSET, 64) NOT = 0
        MOVE "Y" TO WL-FAIL
        MOVE "directory_layout" TO WL-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    COMPUTE WL-DIR-END = WL-H-DIR-OFFSET + 18688
    IF WL-H-DATA-OFFSET < WL-DIR-END
        MOVE "Y" TO WL-FAIL
        MOVE "directory_layout" TO WL-DIAG-CHECK
    END-IF.

WL-CHK-FILE-SIZE.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF WL-H-FILE-SIZE NOT = WL-MAP-LEN
        MOVE "Y" TO WL-FAIL
        MOVE "file_size" TO WL-DIAG-CHECK
        EXIT PARAGRAPH
    END-IF
    COMPUTE WL-DIR-END = WL-H-DIR-OFFSET + 18688
    IF WL-MAP-LEN < WL-DIR-END
        MOVE "Y" TO WL-FAIL
        MOVE "file_size" TO WL-DIAG-CHECK
    END-IF.

WL-CHK-HEADER-CHECKSUM.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    SET ADDRESS OF WL-COVERED TO WL-MAP-PTR
    PERFORM WL-COMPUTE-CHECKSUM
    IF WL-CK-A NOT = WL-H-CK-LOW OR WL-CK-B NOT = WL-H-CK-HIGH
        MOVE "Y" TO WL-FAIL
        MOVE "header_checksum" TO WL-DIAG-CHECK
        MOVE WL-H-CHECKSUM TO WL-DIAG-STORED
        COMPUTE WL-DIAG-COMPUTED = WL-CK-B * 4294967296 + WL-CK-A
    END-IF.

WL-CHK-ARCHITECTURE.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    IF WL-H-TIED-EMBEDDINGS NOT = WL-EXP-TIED-EMBEDDINGS
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "tied_embeddings" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-HIDDEN-SIZE NOT = WL-EXP-HIDDEN-SIZE
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "hidden_size" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-NUM-LAYERS NOT = WL-EXP-NUM-LAYERS
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "num_layers" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-NUM-HEADS NOT = WL-EXP-NUM-HEADS
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "num_heads" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-NUM-KV-HEADS NOT = WL-EXP-NUM-KV-HEADS
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "num_kv_heads" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-HEAD-DIM NOT = WL-EXP-HEAD-DIM
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "head_dim" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-INTERMEDIATE NOT = WL-EXP-INTERMEDIATE
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "intermediate_size" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-VOCAB-SIZE NOT = WL-EXP-VOCAB-SIZE
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "vocab_size" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-HIDDEN-ACT-CODE NOT = WL-EXP-HIDDEN-ACT-CODE
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "hidden_act_code" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-ROPE-TYPE-CODE NOT = WL-EXP-ROPE-TYPE-CODE
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "rope_type_code" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-ROPE-ORIG-MAX NOT = WL-EXP-ROPE-ORIG-MAX
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "rope_original_max_pos" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-BOS-ID NOT = WL-EXP-BOS-ID
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "bos_id" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-EOS-ID NOT = WL-EXP-EOS-ID
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "eos_id" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-START-HEADER-ID NOT = WL-EXP-START-HEADER-ID
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "start_header_id" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-END-HEADER-ID NOT = WL-EXP-END-HEADER-ID
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "end_header_id" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-EOT-ID NOT = WL-EXP-EOT-ID
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "eot_id" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-RMS-NORM-EPS-X NOT = WL-EXP-RMS-NORM-EPS
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "rms_norm_eps" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-ROPE-THETA-X NOT = WL-EXP-ROPE-THETA
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "rope_theta" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-ROPE-FACTOR-X NOT = WL-EXP-ROPE-FACTOR
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "rope_factor" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-ROPE-LOW-FREQ-X NOT = WL-EXP-ROPE-LOW-FREQ
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "rope_low_freq_factor" TO WL-DIAG-CONST
        EXIT PARAGRAPH
    END-IF
    IF WL-H-ROPE-HIGH-FREQ-X NOT = WL-EXP-ROPE-HIGH-FREQ
        MOVE "Y" TO WL-FAIL
        MOVE "architecture" TO WL-DIAG-CHECK
        MOVE "rope_high_freq_factor" TO WL-DIAG-CONST
    END-IF.

WL-CHK-CANONICAL-ORDER.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    PERFORM VARYING WL-ENTRY-IDX FROM 1 BY 1
            UNTIL WL-ENTRY-IDX > 146 OR WL-FAIL = "Y"
        PERFORM WL-ADDRESS-ENTRY
        IF WL-D-NAME NOT = WL-CANON-NAME (WL-ENTRY-IDX)
           OR WL-D-NDIM NOT = WL-CANON-NDIM (WL-ENTRY-IDX)
           OR WL-D-DIM0 NOT = WL-CANON-DIM0 (WL-ENTRY-IDX)
           OR WL-D-DIM1 NOT = WL-CANON-DIM1 (WL-ENTRY-IDX)
           OR WL-D-DIM2 NOT = WL-CANON-DIM2 (WL-ENTRY-IDX)
           OR WL-D-DIM3 NOT = WL-CANON-DIM3 (WL-ENTRY-IDX)
            MOVE "Y" TO WL-FAIL
            MOVE "canonical_order" TO WL-DIAG-CHECK
            COMPUTE WL-DIAG-INDEX = WL-ENTRY-IDX - 1
        END-IF
    END-PERFORM.

WL-CHK-ALIGNMENT.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    PERFORM VARYING WL-ENTRY-IDX FROM 1 BY 1
            UNTIL WL-ENTRY-IDX > 146 OR WL-FAIL = "Y"
        PERFORM WL-ADDRESS-ENTRY
        IF FUNCTION MOD (WL-D-DATA-OFFSET, 64) NOT = 0
            MOVE "Y" TO WL-FAIL
            MOVE "alignment" TO WL-DIAG-CHECK
            COMPUTE WL-DIAG-INDEX = WL-ENTRY-IDX - 1
        END-IF
    END-PERFORM.

WL-CHK-BYTE-LENGTH.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    PERFORM VARYING WL-ENTRY-IDX FROM 1 BY 1
            UNTIL WL-ENTRY-IDX > 146 OR WL-FAIL = "Y"
        PERFORM WL-ADDRESS-ENTRY
        IF WL-D-NDIM = 1
            COMPUTE WL-EXP-BYTES = 4 * WL-D-DIM0
        ELSE
            COMPUTE WL-EXP-BYTES = 4 * WL-D-DIM0 * WL-D-DIM1
        END-IF
        IF WL-D-BYTE-LENGTH NOT = WL-EXP-BYTES
            MOVE "Y" TO WL-FAIL
            MOVE "byte_length" TO WL-DIAG-CHECK
            COMPUTE WL-DIAG-INDEX = WL-ENTRY-IDX - 1
        END-IF
    END-PERFORM.

WL-CHK-OVERLAP.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    MOVE 0 TO WL-PREV-OFFSET
    MOVE 0 TO WL-PREV-END
    PERFORM VARYING WL-ENTRY-IDX FROM 1 BY 1
            UNTIL WL-ENTRY-IDX > 146 OR WL-FAIL = "Y"
        PERFORM WL-ADDRESS-ENTRY
        IF WL-ENTRY-IDX = 1
            IF WL-D-DATA-OFFSET < WL-H-DATA-OFFSET
                MOVE "Y" TO WL-FAIL
                MOVE "overlap" TO WL-DIAG-CHECK
                MOVE 0 TO WL-DIAG-INDEX
            END-IF
        ELSE
            IF WL-D-DATA-OFFSET <= WL-PREV-OFFSET
               OR WL-D-DATA-OFFSET < WL-PREV-END
                MOVE "Y" TO WL-FAIL
                MOVE "overlap" TO WL-DIAG-CHECK
                COMPUTE WL-DIAG-INDEX = WL-ENTRY-IDX - 1
            END-IF
        END-IF
        IF WL-FAIL = "N"
            MOVE WL-D-DATA-OFFSET TO WL-PREV-OFFSET
            COMPUTE WL-PREV-END = WL-D-DATA-OFFSET + WL-D-BYTE-LENGTH
        END-IF
    END-PERFORM.

WL-CHK-BOUNDS.
    IF WL-FAIL = "Y" EXIT PARAGRAPH END-IF
    MOVE 0 TO WL-LAST-END
    PERFORM VARYING WL-ENTRY-IDX FROM 1 BY 1
            UNTIL WL-ENTRY-IDX > 146 OR WL-FAIL = "Y"
        PERFORM WL-ADDRESS-ENTRY
        COMPUTE WL-ENTRY-END = WL-D-DATA-OFFSET + WL-D-BYTE-LENGTH
        IF WL-ENTRY-END > WL-H-FILE-SIZE
            MOVE "Y" TO WL-FAIL
            MOVE "bounds" TO WL-DIAG-CHECK
            COMPUTE WL-DIAG-INDEX = WL-ENTRY-IDX - 1
        END-IF
        MOVE WL-ENTRY-END TO WL-LAST-END
    END-PERFORM
    IF WL-FAIL = "N" AND WL-LAST-END NOT = WL-H-FILE-SIZE
        MOVE "Y" TO WL-FAIL
        MOVE "bounds" TO WL-DIAG-CHECK
        MOVE 145 TO WL-DIAG-INDEX
    END-IF.

*> ---- WL-POPULATE-PARSED: fill WL-PARSED from the 146 entries -------
*> Runs only after all 14 checks pass, so every entry is valid. Stores
*> the metadata WL-TENSOR-PTR (task 4.4) needs: the 64 name bytes, ndim,
*> dim0/dim1 (dim1 is 0 for a 1-D tensor), and the data_offset. No tensor
*> payload byte is read or copied.
WL-POPULATE-PARSED.
    PERFORM VARYING WL-ENTRY-IDX FROM 1 BY 1 UNTIL WL-ENTRY-IDX > 146
        PERFORM WL-ADDRESS-ENTRY
        MOVE WL-D-NAME        TO WL-P-NAME (WL-ENTRY-IDX)
        MOVE WL-D-NDIM        TO WL-P-NDIM (WL-ENTRY-IDX)
        MOVE WL-D-DIM0        TO WL-P-DIM0 (WL-ENTRY-IDX)
        MOVE WL-D-DIM1        TO WL-P-DIM1 (WL-ENTRY-IDX)
        MOVE WL-D-DATA-OFFSET TO WL-P-DATA-OFFSET (WL-ENTRY-IDX)
    END-PERFORM.
