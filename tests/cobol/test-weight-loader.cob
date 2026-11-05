*> tests/cobol/test-weight-loader.cob -> build/test-weight-loader
*> Gate driver for the Weight_Loader (cobol/weight-loader.cob). Same pass/
*> fail discipline as the M2 drivers: each case prints nothing on success
*> and one "MISMATCH ..." line on failure; the driver prints
*> "WEIGHT-LOADER TESTS: all passed" and MOVEs 0 to RETURN-CODE only when no
*> case failed, otherwise it STOP RUNs with a non-zero RETURN-CODE and omits
*> the success line.
*>
*> ---- Task 4.3 scope: the broken-file refusals -----------------------
*> This revision delivers the broken-file refusal section (Requirement 7).
*> It runs the Broken_File_Generator (tools/break_weights.py), which writes
*> 15 single-defect sparse Weight_Files under build/broken/, then WL-LOADs
*> each and asserts the loader refuses it with RETURN-CODE -1, the intended
*> failing-check name in WL-DIAG-CHECK, and a following WL-TENSOR-PTR that
*> returns NULL with a non-success status. The 15 files are deleted after
*> the refusal test (R8.8). Task 4.7 adds the bit-exact spot-check section
*> (PERFORM SPOT-CHECK, below) to this same driver; the success line prints
*> only when every section passed, so adding the spot-check keeps the gate.
*>
*> Non-obvious COBOL features used here (one line each, as the workflow asks):
*>  - A group of paired PIC X(16) FILLER VALUEs is REDEFINEd as an OCCURS
*>    table (TW-CASE) so the 15 (stem, expected-check) pairs are both
*>    initialised and subscriptable.
*>  - MOVE LOW-VALUES then STRING ... INTO leaves the bytes after the path
*>    as NUL, so TW-PATHBUF is a C NUL-terminated path whose ADDRESS is
*>    handed to WL-LOAD (which forwards it to PF-MAP-FILE / open).
*>  - CALL "SYSTEM" is the COBOL built-in that runs a shell command; it runs
*>    the Python generator and deletes the 15 files in cleanup.
*>  - MOVE 0 TO RETURN-CODE before STOP RUN keeps a passing run's process
*>    exit status 0 (STOP RUN uses RETURN-CODE as the exit status).
*>
*> ---- Task 4.7 scope: the bit-exact spot-check (Requirement 9) --------
*> PERFORM SPOT-CHECK (below) WL-LOADs the committed Weight_File, obtains
*> pointers for four tensors spanning 2-D and 1-D (tok_embeddings,
*> layer.0.wq, layer.0.attn_norm, norm), and reads 250 float32 values from
*> predetermined positions through those pointers -- including the first
*> row and the last row of a 2-D tensor and both ends of a 1-D tensor, so
*> offset arithmetic across tensor boundaries is exercised. The values are
*> written in read order as a Raw_Float32_Dump (build/spot-check/dump.bin)
*> and the positions as a manifest (build/spot-check/positions.txt). A
*> companion Python step (tools/spot_check_reference.py) reads the same
*> positions with the Weight_Reader into a reference .npy, and
*> tools/compare_dump.py checks the dump against it with --rtol 0 --atol 0
*> (bit-exact). This is the project gate's bit-exact spot-check.
*>
*> Non-obvious COBOL features the spot-check adds (one line each):
*>  - A COMP-1 OCCURS 250 block (SC-DUMP-ARR) is REDEFINEd as PIC X(1000)
*>    (SC-DUMP-BYTES) and written with one WRITE, giving a headerless
*>    little-endian float32 file that np.fromfile(dtype="<f4") reads.
*>  - A LINKAGE COMP-1 window (SC-WIN) is laid at WL-TENSOR-POINTER and
*>    advanced with SET ... UP BY a u64 byte offset to read a float32 at
*>    a flat element directly from the mapped tensor, no copy.
*>  - The byte offset SC-OFFSET is BINARY-DOUBLE UNSIGNED (u64) because a
*>    tensor's 4*index offset can exceed a 32-bit range.
*>  - A LINE SEQUENTIAL output file (SC-MAN-FILE) writes the manifest one
*>    text line per value; the Python reference reads those exact positions
*>    so the dump and reference can never silently diverge.
IDENTIFICATION DIVISION.
PROGRAM-ID. TEST-WEIGHT-LOADER.

ENVIRONMENT DIVISION.
INPUT-OUTPUT SECTION.
FILE-CONTROL.
    SELECT SC-DUMP-FILE ASSIGN TO SC-DUMP-PATH
        ORGANIZATION IS SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS SC-DUMP-FS.
    SELECT SC-MAN-FILE ASSIGN TO SC-MAN-PATH
        ORGANIZATION IS LINE SEQUENTIAL
        ACCESS MODE IS SEQUENTIAL
        FILE STATUS IS SC-MAN-FS.

DATA DIVISION.
FILE SECTION.
*> The Raw_Float32_Dump: 250 float32 values = 1000 raw bytes, no prefix.
FD SC-DUMP-FILE
   RECORDING MODE IS F.
01 SC-DUMP-REC         PIC X(1000).
*> The positions manifest: one "<tensor_name> <flat_index>" text line each.
FD SC-MAN-FILE.
01 SC-MAN-REC          PIC X(96).

WORKING-STORAGE SECTION.
*> ---- failure counter ------------------------------------------------
01 TW-FAILS            BINARY-LONG VALUE 0.

*> ---- scratch --------------------------------------------------------
01 TW-SYS-RC           BINARY-LONG.
01 TW-CASE-IDX         BINARY-LONG.
*> NUL-terminated path to a broken file, handed (by address) to WL-LOAD.
01 TW-PATHBUF          PIC X(256).

*> ---- the 15 broken-file cases: (file stem, expected failing check) --
*> The stem names the file build/broken/<stem>.bin; the expected check is
*> the WL-DIAG-CHECK the loader must report. They match except "truncated",
*> whose first unsatisfiable check is header_size (the file is cut below
*> the 512-byte header).
01 TW-CASE-DATA.
   05 FILLER PIC X(16) VALUE "magic".
   05 FILLER PIC X(16) VALUE "magic".
   05 FILLER PIC X(16) VALUE "format_version".
   05 FILLER PIC X(16) VALUE "format_version".
   05 FILLER PIC X(16) VALUE "header_size".
   05 FILLER PIC X(16) VALUE "header_size".
   05 FILLER PIC X(16) VALUE "dtype".
   05 FILLER PIC X(16) VALUE "dtype".
   05 FILLER PIC X(16) VALUE "tensor_count".
   05 FILLER PIC X(16) VALUE "tensor_count".
   05 FILLER PIC X(16) VALUE "directory_layout".
   05 FILLER PIC X(16) VALUE "directory_layout".
   05 FILLER PIC X(16) VALUE "file_size".
   05 FILLER PIC X(16) VALUE "file_size".
   05 FILLER PIC X(16) VALUE "header_checksum".
   05 FILLER PIC X(16) VALUE "header_checksum".
   05 FILLER PIC X(16) VALUE "architecture".
   05 FILLER PIC X(16) VALUE "architecture".
   05 FILLER PIC X(16) VALUE "canonical_order".
   05 FILLER PIC X(16) VALUE "canonical_order".
   05 FILLER PIC X(16) VALUE "alignment".
   05 FILLER PIC X(16) VALUE "alignment".
   05 FILLER PIC X(16) VALUE "byte_length".
   05 FILLER PIC X(16) VALUE "byte_length".
   05 FILLER PIC X(16) VALUE "overlap".
   05 FILLER PIC X(16) VALUE "overlap".
   05 FILLER PIC X(16) VALUE "bounds".
   05 FILLER PIC X(16) VALUE "bounds".
   05 FILLER PIC X(16) VALUE "truncated".
   05 FILLER PIC X(16) VALUE "header_size".
01 TW-CASES REDEFINES TW-CASE-DATA.
   05 TW-CASE OCCURS 15 TIMES.
      10 TW-STEM        PIC X(16).
      10 TW-EXPECT      PIC X(16).

*> ---- caller-side argument records for the WEIGHT-LOADER entries -----
   COPY "weight-loader.cpy".

*> ---- spot-check state (Task 4.7) -----------------------------------
*> The 250 read values, held as a COMP-1 OCCURS block and REDEFINEd as a
*> 1000-byte alphanumeric so one WRITE emits the headerless float32 dump.
01 SC-DUMP-ARR.
   05 SC-VAL           COMP-1 OCCURS 250 TIMES.
01 SC-DUMP-BYTES REDEFINES SC-DUMP-ARR PIC X(1000).

01 SC-DUMP-PATH        PIC X(64) VALUE "build/spot-check/dump.bin".
01 SC-MAN-PATH         PIC X(64) VALUE "build/spot-check/positions.txt".
01 SC-DUMP-FS          PIC XX.
01 SC-MAN-FS           PIC XX.

01 SC-N                BINARY-LONG.
01 SC-J                BINARY-DOUBLE.
01 SC-START            BINARY-DOUBLE.
01 SC-COUNT            BINARY-DOUBLE.
01 SC-FLAT             BINARY-DOUBLE.
01 SC-OFFSET           BINARY-DOUBLE UNSIGNED.
01 SC-ROWS             BINARY-LONG.
01 SC-COLS             BINARY-LONG.
01 SC-CURNAME          PIC X(64).
01 SC-OK               PIC X VALUE "Y".
01 SC-FLAT-ED          PIC Z(11)9.

LINKAGE SECTION.
*> A 4-byte window laid at a tensor pointer to read one float32 (no copy).
01 SC-WIN              COMP-1.

PROCEDURE DIVISION.
MAIN.
    MOVE 0 TO TW-FAILS
    PERFORM REFUSAL-TESTS
    PERFORM SPOT-CHECK
    IF TW-FAILS > 0
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF
    DISPLAY "WEIGHT-LOADER TESTS: all passed"
    MOVE 0 TO RETURN-CODE
    STOP RUN.

*> ---- Broken-file refusals (Requirement 7) --------------------------
*> Generate the 15 single-defect files, load each, and assert the loader
*> refuses it naming the intended check, then delete the files.
REFUSAL-TESTS.
    CALL "SYSTEM" USING ".venv/bin/python -m tools.break_weights >/dev/null"
         RETURNING TW-SYS-RC
    END-CALL
    IF TW-SYS-RC NOT = 0
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH setup: break_weights returned " TW-SYS-RC
        EXIT PARAGRAPH
    END-IF
    PERFORM VARYING TW-CASE-IDX FROM 1 BY 1 UNTIL TW-CASE-IDX > 15
        PERFORM ONE-REFUSAL
    END-PERFORM
    CALL "SYSTEM" USING "rm -f build/broken/*.bin"
         RETURNING TW-SYS-RC
    END-CALL.

*> ---- One broken file: WL-LOAD must refuse it -----------------------
*> Builds the NUL-terminated path, loads it, and checks the refusal
*> contract: RETURN-CODE -1, WL-DIAG-CHECK equal to the intended check,
*> and a following WL-TENSOR-PTR returning NULL with RETURN-CODE -1 (R7.5).
ONE-REFUSAL.
    MOVE LOW-VALUES TO TW-PATHBUF
    STRING "build/broken/" DELIMITED BY SIZE
           FUNCTION TRIM (TW-STEM (TW-CASE-IDX)) DELIMITED BY SIZE
           ".bin" DELIMITED BY SIZE
           INTO TW-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF TW-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = -1
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TW-STEM (TW-CASE-IDX))
                ": WL-LOAD expected rc -1 got " RETURN-CODE
        EXIT PARAGRAPH
    END-IF
    IF WL-DIAG-CHECK NOT = TW-EXPECT (TW-CASE-IDX)
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TW-STEM (TW-CASE-IDX))
                ": check was '" FUNCTION TRIM (WL-DIAG-CHECK)
                "' expected '" FUNCTION TRIM (TW-EXPECT (TW-CASE-IDX)) "'"
    END-IF
    *> A tensor lookup after a refused load must hand out nothing.
    MOVE "tok_embeddings" TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE -9 TO WL-TENSOR-DIM0
    MOVE -9 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = -1
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TW-STEM (TW-CASE-IDX))
                ": WL-TENSOR-PTR after refusal expected rc -1 got "
                RETURN-CODE
    END-IF
    IF WL-TENSOR-POINTER NOT = NULL
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH " FUNCTION TRIM (TW-STEM (TW-CASE-IDX))
                ": WL-TENSOR-PTR after refusal returned a non-NULL pointer"
    END-IF.

*> ---- Bit-exact spot-check (Requirement 9) --------------------------
*> Load the committed Weight_File, obtain pointers for four tensors
*> spanning 2-D and 1-D, read 250 float32 values from predetermined
*> positions through those pointers (first row and last row of a 2-D
*> tensor and both ends of a 1-D tensor), write them in read order as a
*> Raw_Float32_Dump plus a positions manifest, then have a Python step
*> build the reference from the same positions and compare byte-for-byte
*> with zero tolerance. Any load/lookup failure or any differing bit adds
*> a failure (so the success line is withheld and the exit status is
*> non-zero).
SPOT-CHECK.
    MOVE "Y" TO SC-OK
    CALL "SYSTEM" USING "mkdir -p build/spot-check" RETURNING TW-SYS-RC
    END-CALL
    *> WL-LOAD the committed file (full structural validation, no payload).
    MOVE LOW-VALUES TO TW-PATHBUF
    STRING "models/cobotron/weights.bin" DELIMITED BY SIZE
           INTO TW-PATHBUF
    END-STRING
    SET WL-PATH-PTR TO ADDRESS OF TW-PATHBUF
    CALL "WL-LOAD" USING WL-PATH-PTR WL-DIAG
    END-CALL
    IF RETURN-CODE NOT = 0
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH spot-check: WL-LOAD of committed file failed, "
                "check '" FUNCTION TRIM (WL-DIAG-CHECK) "'"
        EXIT PARAGRAPH
    END-IF
    *> Open the dump (binary) and manifest (text) outputs.
    OPEN OUTPUT SC-DUMP-FILE
    IF SC-DUMP-FS NOT = "00"
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH spot-check: cannot open " SC-DUMP-PATH
        EXIT PARAGRAPH
    END-IF
    OPEN OUTPUT SC-MAN-FILE
    IF SC-MAN-FS NOT = "00"
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH spot-check: cannot open " SC-MAN-PATH
        CLOSE SC-DUMP-FILE
        EXIT PARAGRAPH
    END-IF
    MOVE 0 TO SC-N
    *> tok_embeddings (2-D [128256, 2048]): 50 from row 0, 50 from the last
    *> row -- exercises the first row and the last row of a 2-D tensor.
    MOVE "tok_embeddings" TO SC-CURNAME
    PERFORM SC-LOOKUP
    IF SC-OK = "Y"
        MOVE 0 TO SC-START
        MOVE 50 TO SC-COUNT
        PERFORM SC-READ-BLOCK
        COMPUTE SC-START = (SC-ROWS - 1) * SC-COLS
        MOVE 50 TO SC-COUNT
        PERFORM SC-READ-BLOCK
    END-IF
    *> layer.0.wq (2-D [2048, 2048]): 25 from row 0, 25 from the last row.
    IF SC-OK = "Y"
        MOVE "layer.0.wq" TO SC-CURNAME
        PERFORM SC-LOOKUP
    END-IF
    IF SC-OK = "Y"
        MOVE 0 TO SC-START
        MOVE 25 TO SC-COUNT
        PERFORM SC-READ-BLOCK
        COMPUTE SC-START = (SC-ROWS - 1) * SC-COLS
        MOVE 25 TO SC-COUNT
        PERFORM SC-READ-BLOCK
    END-IF
    *> layer.0.attn_norm (1-D [2048]): 25 from the start, 25 from the end.
    IF SC-OK = "Y"
        MOVE "layer.0.attn_norm" TO SC-CURNAME
        PERFORM SC-LOOKUP
    END-IF
    IF SC-OK = "Y"
        MOVE 0 TO SC-START
        MOVE 25 TO SC-COUNT
        PERFORM SC-READ-BLOCK
        COMPUTE SC-START = SC-ROWS - 25
        MOVE 25 TO SC-COUNT
        PERFORM SC-READ-BLOCK
    END-IF
    *> norm (1-D [2048]): 25 from the start, 25 from the end.
    IF SC-OK = "Y"
        MOVE "norm" TO SC-CURNAME
        PERFORM SC-LOOKUP
    END-IF
    IF SC-OK = "Y"
        MOVE 0 TO SC-START
        MOVE 25 TO SC-COUNT
        PERFORM SC-READ-BLOCK
        COMPUTE SC-START = SC-ROWS - 25
        MOVE 25 TO SC-COUNT
        PERFORM SC-READ-BLOCK
    END-IF
    *> Emit the dump in one WRITE (250 values = 1000 bytes), close outputs.
    WRITE SC-DUMP-REC FROM SC-DUMP-BYTES
    END-WRITE
    CLOSE SC-DUMP-FILE
    CLOSE SC-MAN-FILE
    CALL "WL-UNMAP" END-CALL
    IF SC-OK NOT = "Y"
        EXIT PARAGRAPH
    END-IF
    *> Build the reference from the same positions, then compare the dump
    *> byte-for-byte with zero tolerance. Either step's non-zero exit is a
    *> failure (compare_dump reports the index and diffs on a mismatch).
    CALL "SYSTEM" USING
         ".venv/bin/python -m tools.spot_check_reference "
      &  "models/cobotron/weights.bin build/spot-check/positions.txt "
      &  "build/spot-check/ref.npy >/dev/null "
      &  "&& .venv/bin/python -m tools.compare_dump "
      &  "build/spot-check/dump.bin build/spot-check/ref.npy "
      &  "--rtol 0 --atol 0"
         RETURNING TW-SYS-RC
    END-CALL
    IF TW-SYS-RC NOT = 0
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH spot-check: dump differs from the Weight_Reader "
                "reference (compare_dump exit " TW-SYS-RC ")"
    END-IF.

*> ---- One tensor lookup for the spot-check --------------------------
*> Looks up SC-CURNAME, recording dim0/dim1 and clearing SC-OK on any
*> load/lookup miss so the caller stops reading and reports the failure.
SC-LOOKUP.
    MOVE SC-CURNAME TO WL-TENSOR-NAME
    SET WL-TENSOR-POINTER TO NULL
    MOVE 0 TO WL-TENSOR-DIM0
    MOVE 0 TO WL-TENSOR-DIM1
    CALL "WL-TENSOR-PTR" USING WL-TENSOR-NAME WL-TENSOR-POINTER
                               WL-TENSOR-DIM0 WL-TENSOR-DIM1
    END-CALL
    IF RETURN-CODE NOT = 0 OR WL-TENSOR-POINTER = NULL
        ADD 1 TO TW-FAILS
        DISPLAY "MISMATCH spot-check: lookup of '"
                FUNCTION TRIM (SC-CURNAME) "' failed, rc " RETURN-CODE
        MOVE "N" TO SC-OK
        EXIT PARAGRAPH
    END-IF
    MOVE WL-TENSOR-DIM0 TO SC-ROWS
    MOVE WL-TENSOR-DIM1 TO SC-COLS.

*> ---- Read SC-COUNT consecutive elements from SC-START --------------
*> Reads the float32 at mapping_start + data_offset + 4*flat through the
*> loader's pointer for each flat index in [SC-START, SC-START+SC-COUNT),
*> stores it in SC-VAL in read order, and writes the position to the
*> manifest so the Python reference reads the identical positions.
SC-READ-BLOCK.
    PERFORM VARYING SC-J FROM 0 BY 1 UNTIL SC-J >= SC-COUNT
        COMPUTE SC-FLAT = SC-START + SC-J
        ADD 1 TO SC-N
        SET ADDRESS OF SC-WIN TO WL-TENSOR-POINTER
        COMPUTE SC-OFFSET = SC-FLAT * 4
        SET ADDRESS OF SC-WIN UP BY SC-OFFSET
        MOVE SC-WIN TO SC-VAL (SC-N)
        MOVE SC-FLAT TO SC-FLAT-ED
        MOVE SPACES TO SC-MAN-REC
        STRING FUNCTION TRIM (SC-CURNAME) DELIMITED BY SIZE
               " " DELIMITED BY SIZE
               FUNCTION TRIM (SC-FLAT-ED) DELIMITED BY SIZE
               INTO SC-MAN-REC
        END-STRING
        WRITE SC-MAN-REC
        END-WRITE
    END-PERFORM.
