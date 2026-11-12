*> cobol/kv-cache.cob (program-id KV-CACHE, data prefix KV-)
*> The stateful key/value cache (Requirement 4): 16 layers x 2048 positions x
*> 512 elements of keys and of values, accumulated across Forward_Pass calls
*> within one sequence so attention is causal by construction.
*>
*>   CALL "KV-RESET"
*>   CALL "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC
*>   CALL "KV-READ"  USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR
*>
*> KV-RESET sets KV-SEQ-LEN to 0 so a later read of any position of a previous
*> sequence returns nothing (R4.4). KV-STORE copies the two 512-float rows into
*> slot [layer+1, pos+1] and grows KV-SEQ-LEN to max(current, pos+1) (R4.2).
*> KV-READ, for pos < KV-SEQ-LEN, hands out the stored rows' addresses with no
*> copy (R4.3). Every entry bounds-checks layer 0..15 and position 0..2047
*> first; a violation (or a not-yet-stored read) returns -1 with NULL pointers
*> / no store and leaves prior contents and KV-SEQ-LEN unchanged (R4.1, R4.5,
*> R4.6).
*>
*> ---- Non-obvious COBOL features used here (one line each) -----------
*>  - This program is NOT declared INITIAL, so GnuCOBOL keeps its
*>    WORKING-STORAGE between CALLs: the 128 MiB key/value stores live here,
*>    in this one program, so no caller carries them and the addresses
*>    KV-READ hands out stay valid across later calls (the M3 Weight_Loader
*>    pointer idiom).
*>  - The stores are 3-dimensional tables (16 layers x 2048 slots x 512
*>    COMP-1), so KV-K-SLOT(l, p) names one 512-float row group and
*>    KV-K-EL(l, p, e) one element; the 0-based layer/position map to COBOL's
*>    1-based OCCURS subscripts through the +1 on each dimension.
*>  - KV-STORE copies a row with one group MOVE (KV-KVEC, a 2048-byte COMP-1
*>    group, into the matching KV-K-SLOT group) rather than an element loop.
*>  - KV-READ returns ADDRESS OF KV-K-EL(l, p, 1): the 512 elements of one
*>    position are contiguous, so the caller lays one COMP-1 OCCURS 512 window
*>    over the pointer and reads the whole row with no copy.
*>  - SET ptr TO NULL marks an invalid/unstored slot; the caller tests it with
*>    IF ptr = NULL before dereferencing.
*>  - Every ENTRY ends with GOBACK and there are no helper paragraphs, so the
*>    ordering whose violation crashed PF-MAP-FILE in M2 cannot arise here.
IDENTIFICATION DIVISION.
PROGRAM-ID. KV-CACHE.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- Persisted cache state (survives between calls) ----------------
*> KV-SEQ-LEN is the single global sequence length: the number of positions
*> stored so far in the current sequence (every layer stores the same
*> positions in lockstep in the forward pass). A read of pos < KV-SEQ-LEN is a
*> stored position; pos >= KV-SEQ-LEN is not yet stored. VALUE 0 initialises it
*> at load so the cache reads nothing before the first store, even without a
*> KV-RESET (an EXTERNAL item could not carry this VALUE, but plain
*> WORKING-STORAGE can).
01 KV-SEQ-LEN          BINARY-LONG VALUE 0.

*> ---- The 128 MiB key and value stores (64 MiB each) ----------------
*> 16 * 2048 * 512 COMP-1 = 16,777,216 floats = 67,108,864 bytes per store.
01 KV-KEYS.
   05 KV-K-A OCCURS 16 TIMES.
      10 KV-K-SLOT OCCURS 2048 TIMES.
         15 KV-K-EL   COMP-1 OCCURS 512 TIMES.
01 KV-VALS.
   05 KV-V-A OCCURS 16 TIMES.
      10 KV-V-SLOT OCCURS 2048 TIMES.
         15 KV-V-EL   COMP-1 OCCURS 512 TIMES.

*> ---- Index scratch -------------------------------------------------
01 KV-L1               BINARY-LONG.   *> layer subscript, KV-LAYER + 1
01 KV-P1               BINARY-LONG.   *> position subscript, KV-POS + 1
01 KV-NEWLEN           BINARY-LONG.   *> KV-POS + 1, the candidate new length

LINKAGE SECTION.
01 KV-LAYER             BINARY-LONG.
01 KV-POS               BINARY-LONG.
01 KV-KVEC.
   05 KV-KVEC-EL        COMP-1 OCCURS 512 TIMES.
01 KV-VVEC.
   05 KV-VVEC-EL        COMP-1 OCCURS 512 TIMES.
01 KV-KEY-PTR           USAGE POINTER.
01 KV-VAL-PTR           USAGE POINTER.

PROCEDURE DIVISION.
*> Primary entry: unused by callers. Real CALLs arrive at the ENTRY points
*> below, so a CALL by the program-id just returns cleanly.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- KV-RESET: start a new sequence --------------------------------
*> Sets KV-SEQ-LEN to 0 so a subsequent KV-READ of any position returns
*> nothing for the previous sequence (R4.4). The stored bytes are left as they
*> are; they become unreachable because every read now fails the pos <
*> KV-SEQ-LEN test and are overwritten on the next store.
ENTRY "KV-RESET".
    MOVE 0 TO KV-SEQ-LEN
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- KV-STORE: store a position's key and value rows ---------------
*> Bounds-checks layer 0..15 and position 0..2047 first; a violation stores
*> nothing, leaves prior contents and KV-SEQ-LEN unchanged, and returns -1
*> (R4.6). Otherwise copies the 512-float key and value rows into slot
*> [layer+1, pos+1] with two group MOVEs, grows KV-SEQ-LEN to max(current,
*> pos+1) (R4.2), and returns 0.
ENTRY "KV-STORE" USING KV-LAYER KV-POS KV-KVEC KV-VVEC.
    IF KV-LAYER < 0 OR KV-LAYER > 15
       OR KV-POS < 0 OR KV-POS > 2047
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    COMPUTE KV-L1 = KV-LAYER + 1
    COMPUTE KV-P1 = KV-POS + 1
    MOVE KV-KVEC TO KV-K-SLOT (KV-L1, KV-P1)
    MOVE KV-VVEC TO KV-V-SLOT (KV-L1, KV-P1)
    COMPUTE KV-NEWLEN = KV-POS + 1
    IF KV-NEWLEN > KV-SEQ-LEN
        MOVE KV-NEWLEN TO KV-SEQ-LEN
    END-IF
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- KV-READ: hand out stored key and value row pointers -----------
*> Defaults both pointers to NULL. Bounds-checks layer 0..15 and position
*> 0..2047 first; a violation returns -1 with NULL pointers (R4.6). A position
*> at or beyond KV-SEQ-LEN is not yet stored, so it also returns -1 with NULL
*> pointers (R4.3, R4.5). Otherwise sets the two pointers to the addresses of
*> the stored 512-float rows (contiguous, read with no copy) and returns 0.
*> The addresses stay valid across later calls because this program is not
*> INITIAL.
ENTRY "KV-READ" USING KV-LAYER KV-POS KV-KEY-PTR KV-VAL-PTR.
    SET KV-KEY-PTR TO NULL
    SET KV-VAL-PTR TO NULL
    IF KV-LAYER < 0 OR KV-LAYER > 15
       OR KV-POS < 0 OR KV-POS > 2047
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    IF KV-POS >= KV-SEQ-LEN
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    COMPUTE KV-L1 = KV-LAYER + 1
    COMPUTE KV-P1 = KV-POS + 1
    SET KV-KEY-PTR TO ADDRESS OF KV-K-EL (KV-L1, KV-P1, 1)
    SET KV-VAL-PTR TO ADDRESS OF KV-V-EL (KV-L1, KV-P1, 1)
    MOVE 0 TO RETURN-CODE
    GOBACK.
