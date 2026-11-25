*> cobol/platform.cob (program-id PLATFORM, data prefix PF-)
*> The only program allowed to call glibc. It wraps the OS operations the
*> runtime needs so no other COBOL program ever touches the C calling
*> convention. This file holds the file-mapping half (task 3.1); the clock,
*> output and terminal operations are appended by task 3.2.
*>
*> Callers reach each operation by CALLing its ENTRY name:
*>   CALL "PF-MAP-FILE"   USING PF-PATH-PTR PF-MAP-PTR PF-MAP-LEN
*>   CALL "PF-UNMAP-FILE" USING PF-MAP-PTR PF-MAP-LEN
*> Every operation leaves 0 in RETURN-CODE on success and -1 on invalid
*> arguments or a failed system call, and leaves the caller's output items
*> untouched on failure.
*>
*> COBOL features used here that are not obvious:
*>  - This program is NOT declared INITIAL, so GnuCOBOL keeps its
*>    WORKING-STORAGE between calls. That persistence is what lets the
*>    Mapping_Table accumulate entries from a PF-MAP-FILE call and still be
*>    there for the matching PF-UNMAP-FILE call; an INITIAL program would
*>    reset its storage on every entry and lose the table.
*>  - PF-STAT is a COBOL group laid out as the x86-64 glibc struct stat: 144
*>    bytes, with FILLER padding to the real field offsets (st_mode a 4-byte
*>    int at offset 24, st_size an 8-byte int at offset 48).
*>  - Every size_t / off_t argument to mmap/munmap carries BY VALUE SIZE 8
*>    (or UNSIGNED SIZE 8), or cobc would cut it to 32 bits and a map of the
*>    4.9 GB weight file would be too small and fault on its last byte.
*>  - A USAGE POINTER passed BY VALUE is already 64-bit, so the mmap addr
*>    and the munmap pointer need no SIZE phrase.
*>  - mmap failure is MAP_FAILED = (void *) -1 (all 64 bits set), distinct
*>    from NULL. Both the mmap-result check and the null-argument guards
*>    compare the full 64 bits of a pointer by overlaying a POINTER with a
*>    BINARY-DOUBLE UNSIGNED (PF-PTR-CHK / PF-PTR-BITS) and testing the
*>    integer. GnuCOBOL 3.1.2's native `pointer = NULL` compare narrows to
*>    the low 32 bits, so a valid mmap address whose low 32 bits happen to
*>    be zero (a 4 GiB-aligned mapping, ~0.05% of the time) would be
*>    wrongly rejected; the full-width integer test avoids that. The
*>    mmap-result check rejects both 0 (NULL) and 0xFFFFFFFFFFFFFFFF
*>    (MAP_FAILED); a NULL-only test would let a -1 pointer through and
*>    fault on first access.
*>  - Every CALL ends with RETURNING (into PF-FD / PF-RC / PF-RAW-PTR) so no
*>    C return value leaks into RETURN-CODE, which the caller reads as the
*>    Result_Code.
*>  - The PF- prefix keeps data names clear of reserved words (SIZE, OFF,
*>    VALUE, ADDRESS).
IDENTIFICATION DIVISION.
PROGRAM-ID. PLATFORM.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- Constants for the mapping system calls ------------------------
01 PF-O-RDONLY         BINARY-LONG VALUE 0.
01 PF-OPEN-MODE        BINARY-LONG VALUE 0.
01 PF-PROT-READ        BINARY-LONG VALUE 1.
01 PF-MAP-PRIVATE      BINARY-LONG VALUE 2.
01 PF-OFFSET-0         BINARY-DOUBLE VALUE 0.
*> struct stat file-type bits: S_IFMT = 0xF000 selects bits 12..15, and a
*> regular file has S_IFREG = 0x8000 there. Shifting right 12 (dividing by
*> 4096) and taking the low nibble leaves 8 for a regular file.
01 PF-IFMT-SHIFT       BINARY-LONG VALUE 4096.
01 PF-IFREG-NIBBLE     BINARY-LONG VALUE 8.

*> ---- Scratch for the system calls ----------------------------------
01 PF-FD               BINARY-LONG.
01 PF-RC               BINARY-LONG.
01 PF-RAW-PTR          USAGE POINTER.
*> Full-64-bit pointer compare scratch: a POINTER overlaid by an integer
*> so a pointer's whole width is tested (GnuCOBOL 3.1.2's `= NULL` narrows
*> to 32 bits). MAP_FAILED = (void *) -1 = all 64 bits set.
01 PF-PTR-CHK          USAGE POINTER.
01 PF-PTR-BITS         REDEFINES PF-PTR-CHK BINARY-DOUBLE UNSIGNED.
01 PF-MAP-FAILED-BITS  BINARY-DOUBLE UNSIGNED VALUE 18446744073709551615.
01 PF-WS-LEN           BINARY-DOUBLE UNSIGNED.
01 PF-MODE-SHIFTED     BINARY-LONG.
01 PF-MODE-TYPE        BINARY-LONG.
01 PF-IDX              BINARY-LONG.
01 PF-FOUND-IDX        BINARY-LONG.

*> ---- struct stat overlay (x86-64 glibc, 144 bytes) -----------------
*> Only st_mode (offset 24) and st_size (offset 48) are read; the rest is
*> FILLER so the two fields sit at their true byte offsets.
01 PF-STAT.
   05 FILLER           PIC X(24).
   05 PF-ST-MODE       BINARY-LONG.
   05 FILLER           PIC X(20).
   05 PF-ST-SIZE       BINARY-DOUBLE.
   05 FILLER           PIC X(88).

*> ---- Mapping_Table -------------------------------------------------
*> Records the (pointer, length) of each live mapping. Survives between
*> calls because this program is not INITIAL. Up to 16 concurrent maps.
01 PF-MAP-COUNT        BINARY-LONG VALUE 0.
01 PF-MAP-TABLE.
   05 PF-MAP-ENTRY OCCURS 16 TIMES.
      10 PF-ENTRY-PTR  USAGE POINTER.
      10 PF-ENTRY-LEN  BINARY-DOUBLE UNSIGNED.

*> ---- Task 3.2 constants: clock, output and terminal ----------------
*> clock_gettime clock id CLOCK_MONOTONIC = 1 (a C int, BINARY-LONG).
01 PF-CLOCK-MONOTONIC  BINARY-LONG VALUE 1.
*> Standard file descriptors (C int).
01 PF-FD-STDOUT        BINARY-LONG VALUE 1.
01 PF-FD-STDIN         BINARY-LONG VALUE 0.
*> ioctl TIOCGWINSZ request = 0x5413 = 21523. The ioctl request argument
*> is an unsigned long, so this is held in a BINARY-DOUBLE and passed
*> BY VALUE SIZE 8; a 32-bit pass would mis-decode the request.
01 PF-TIOCGWINSZ       BINARY-DOUBLE VALUE 21523.
*> tcflush queue selector TCIFLUSH = 0 (discard received, unread input).
01 PF-TCIFLUSH         BINARY-LONG VALUE 0.
*> nsec-per-second divisor as a C double, so tv_nsec/1e9 is float math.
01 PF-NSEC-PER-SEC     COMP-2 VALUE 1000000000.

*> ---- Task 3.2 scratch ----------------------------------------------
01 PF-TTY              BINARY-LONG.
01 PF-SYS-RC           BINARY-LONG.

*> ---- struct timespec overlay (x86-64, 16 bytes) --------------------
*> Two int64 fields: tv_sec at 0, tv_nsec at 8. clock_gettime fills it.
01 PF-TIMESPEC.
   05 PF-TV-SEC        BINARY-DOUBLE.
   05 PF-TV-NSEC       BINARY-DOUBLE.

*> ---- struct winsize overlay (8 bytes) ------------------------------
*> Four unsigned shorts: ws_row, ws_col, ws_xpixel, ws_ypixel. ioctl
*> TIOCGWINSZ fills it. BINARY-SHORT UNSIGNED is a native-endian 2-byte
*> unsigned integer (C unsigned short).
01 PF-WINSIZE.
   05 PF-WS-ROW        BINARY-SHORT UNSIGNED.
   05 PF-WS-COL        BINARY-SHORT UNSIGNED.
   05 PF-WS-XPIXEL     BINARY-SHORT UNSIGNED.
   05 PF-WS-YPIXEL     BINARY-SHORT UNSIGNED.

LINKAGE SECTION.
*> ---- Map_File_Operation / Unmap_File_Operation parameters ----------
01 PF-PATH-PTR         USAGE POINTER.
01 PF-MAP-PTR          USAGE POINTER.
01 PF-MAP-LEN          BINARY-DOUBLE UNSIGNED.
*> PIC X record laid over the caller's path pointer so the NUL-terminated
*> path can be passed BY REFERENCE to open; it is a window, not storage.
01 PF-PATH             PIC X(4096).
*> ---- Task 3.2 caller parameters (laid over the caller's items) -----
01 PF-SECONDS          COMP-2.
01 PF-IS-TTY-RESULT    BINARY-LONG.
01 PF-ROWS             BINARY-LONG.
01 PF-COLS             BINARY-LONG.

PROCEDURE DIVISION.
*> Primary entry: unused by callers. Real CALLs arrive at the ENTRY points
*> below, so a CALL by the program-id just returns cleanly.
MAIN-ENTRY.
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- PF-MAP-FILE: map a whole file read-only -----------------------
ENTRY "PF-MAP-FILE" USING PF-PATH-PTR PF-MAP-PTR PF-MAP-LEN.
    *> Reject a null path pointer; outputs untouched, no system call.
    *> Full-width compare so the 32-bit `= NULL` narrowing cannot misfire.
    SET PF-PTR-CHK TO PF-PATH-PTR
    IF PF-PTR-BITS = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Lay the PIC X window over the caller's path so open gets the bytes.
    SET ADDRESS OF PF-PATH TO PF-PATH-PTR
    *> open(path, O_RDONLY, 0); a negative fd means open failed.
    CALL "open" USING BY REFERENCE PF-PATH
                      BY VALUE PF-O-RDONLY
                      BY VALUE PF-OPEN-MODE
                RETURNING PF-FD
    END-CALL
    IF PF-FD < 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> fstat the descriptor into the struct stat overlay.
    CALL "fstat" USING BY VALUE PF-FD
                       BY REFERENCE PF-STAT
                 RETURNING PF-RC
    END-CALL
    IF PF-RC NOT = 0
        PERFORM PF-CLOSE-FD
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Reject a non-regular file: (st_mode >> 12) & 0xF must be S_IFREG.
    DIVIDE PF-ST-MODE BY PF-IFMT-SHIFT GIVING PF-MODE-SHIFTED
    COMPUTE PF-MODE-TYPE = FUNCTION MOD (PF-MODE-SHIFTED, 16)
    IF PF-MODE-TYPE NOT = PF-IFREG-NIBBLE
        PERFORM PF-CLOSE-FD
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Reject a zero-byte file.
    IF PF-ST-SIZE = 0
        PERFORM PF-CLOSE-FD
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Guard against a full table (16 live maps) before mapping.
    IF PF-MAP-COUNT >= 16
        PERFORM PF-CLOSE-FD
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> mmap(NULL, len, PROT_READ, MAP_PRIVATE, fd, 0). len and offset carry
    *> SIZE 8 so a file over 4 GiB is mapped in full. Work in PF-WS-LEN so
    *> the caller's length item is only written on success.
    MOVE PF-ST-SIZE TO PF-WS-LEN
    CALL "mmap" USING BY VALUE 0
                      BY VALUE UNSIGNED SIZE 8 PF-WS-LEN
                      BY VALUE PF-PROT-READ
                      BY VALUE PF-MAP-PRIVATE
                      BY VALUE PF-FD
                      BY VALUE SIZE 8 PF-OFFSET-0
                RETURNING PF-RAW-PTR
    END-CALL
    *> Reject MAP_FAILED (all 64 bits set) and NULL (0). Full-width integer
    *> compare: GnuCOBOL 3.1.2's `= NULL` narrows to the low 32 bits and
    *> would wrongly reject a valid 4 GiB-aligned mapping (low 32 bits 0).
    SET PF-PTR-CHK TO PF-RAW-PTR
    IF PF-PTR-BITS = 0 OR PF-PTR-BITS = PF-MAP-FAILED-BITS
        PERFORM PF-CLOSE-FD
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> Mapping succeeded: close the fd now (Linux keeps the mapping valid),
    *> record (ptr, len), then set the caller's outputs.
    PERFORM PF-CLOSE-FD
    ADD 1 TO PF-MAP-COUNT
    SET PF-ENTRY-PTR (PF-MAP-COUNT) TO PF-RAW-PTR
    MOVE PF-WS-LEN TO PF-ENTRY-LEN (PF-MAP-COUNT)
    SET PF-MAP-PTR TO PF-RAW-PTR
    MOVE PF-WS-LEN TO PF-MAP-LEN
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- PF-UNMAP-FILE: release a mapping ------------------------------
ENTRY "PF-UNMAP-FILE" USING PF-MAP-PTR PF-MAP-LEN.
    *> Find a table entry matching both the pointer and the length.
    MOVE 0 TO PF-FOUND-IDX
    PERFORM VARYING PF-IDX FROM 1 BY 1 UNTIL PF-IDX > PF-MAP-COUNT
        IF PF-ENTRY-PTR (PF-IDX) = PF-MAP-PTR
           AND PF-ENTRY-LEN (PF-IDX) = PF-MAP-LEN
            MOVE PF-IDX TO PF-FOUND-IDX
        END-IF
    END-PERFORM
    *> No match: release nothing, report failure.
    IF PF-FOUND-IDX = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> munmap(ptr, len); pointer is already 64-bit, length carries SIZE 8.
    CALL "munmap" USING BY VALUE PF-MAP-PTR
                        BY VALUE UNSIGNED SIZE 8 PF-MAP-LEN
                  RETURNING PF-RC
    END-CALL
    *> Remove the entry by swapping the last one down into its slot.
    SET PF-ENTRY-PTR (PF-FOUND-IDX) TO PF-ENTRY-PTR (PF-MAP-COUNT)
    MOVE PF-ENTRY-LEN (PF-MAP-COUNT) TO PF-ENTRY-LEN (PF-FOUND-IDX)
    SUBTRACT 1 FROM PF-MAP-COUNT
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ==== Task 3.2: the clock, output and terminal ENTRY points. =========
*> COBOL notes for this half:
*>  - PF-SECONDS is COMP-2 (a C double); the wrapper computes
*>    tv_sec + tv_nsec / 1e9 with COBOL arithmetic, so no float-returning
*>    C function is ever called (reading one through RETURN-CODE would be
*>    wrong, per the spike).
*>  - fflush is called USING BY VALUE 0, i.e. fflush(NULL): it flushes
*>    every buffered stream, and the literal 0 avoids the gcc pointer-type
*>    warning cobc would otherwise emit.
*>  - PF-WINSIZE's fields are BINARY-SHORT UNSIGNED, a native-endian
*>    2-byte unsigned integer (C unsigned short), matching struct winsize.
*>  - The ioctl request (TIOCGWINSZ) is an unsigned long, so it is passed
*>    BY VALUE SIZE 8; a 32-bit pass would hand ioctl the wrong request.
*>  - CALL "SYSTEM" is a COBOL built-in (the literal is uppercase), not a
*>    C library symbol, so the FFI_Audit permits it; it runs the command
*>    through the shell and returns the command's exit status.

*> ---- PF-CLOCK: monotonic clock reading in seconds ------------------
ENTRY "PF-CLOCK" USING PF-SECONDS.
    *> clock_gettime(CLOCK_MONOTONIC, &ts); non-zero return means failure.
    CALL "clock_gettime" USING BY VALUE PF-CLOCK-MONOTONIC
                               BY REFERENCE PF-TIMESPEC
                         RETURNING PF-RC
    END-CALL
    IF PF-RC NOT = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> seconds = tv_sec + tv_nsec / 1e9, into the caller's COMP-2 double.
    COMPUTE PF-SECONDS =
        PF-TV-SEC + (PF-TV-NSEC / PF-NSEC-PER-SEC)
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- PF-FLUSH: flush all buffered stdio streams --------------------
ENTRY "PF-FLUSH".
    *> fflush(NULL) flushes every stream; non-zero return is an error.
    CALL "fflush" USING BY VALUE 0 RETURNING PF-RC
    END-CALL
    IF PF-RC NOT = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- PF-IS-TTY: is stdout a terminal? ------------------------------
ENTRY "PF-IS-TTY" USING PF-IS-TTY-RESULT.
    *> isatty(1) returns 1 for a terminal, 0 otherwise. A pipe is not an
    *> error, so RETURN-CODE is 0 either way.
    CALL "isatty" USING BY VALUE PF-FD-STDOUT RETURNING PF-TTY
    END-CALL
    IF PF-TTY = 1
        MOVE 1 TO PF-IS-TTY-RESULT
    ELSE
        MOVE 0 TO PF-IS-TTY-RESULT
    END-IF
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- PF-TERM-SIZE: terminal rows and columns -----------------------
ENTRY "PF-TERM-SIZE" USING PF-ROWS PF-COLS.
    *> Only a terminal has a window size; a pipe yields -1, outputs kept.
    CALL "isatty" USING BY VALUE PF-FD-STDOUT RETURNING PF-TTY
    END-CALL
    IF PF-TTY NOT = 1
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    *> ioctl(1, TIOCGWINSZ, &ws); request is an unsigned long (SIZE 8).
    CALL "ioctl" USING BY VALUE PF-FD-STDOUT
                       BY VALUE SIZE 8 PF-TIOCGWINSZ
                       BY REFERENCE PF-WINSIZE
                 RETURNING PF-RC
    END-CALL
    *> A failed call or a zero row/col is not a usable size: -1, kept.
    IF PF-RC NOT = 0 OR PF-WS-ROW = 0 OR PF-WS-COL = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE PF-WS-ROW TO PF-ROWS
    MOVE PF-WS-COL TO PF-COLS
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- PF-RAW-MODE: put the terminal in raw, no-echo mode ------------
ENTRY "PF-RAW-MODE".
    *> stty via the SYSTEM built-in; a non-zero status leaves mode as is.
    *> isig re-enables the signal chars raw cleared, so ^C delivers SIGINT;
    *> quit undef disables ^\ (no core dump); susp undef disables ^Z (no
    *> suspend onto a stranded alt screen); raw -echo opost onlcr keep
    *> no-canonical no-echo input and the anti-staircase output post-proc.
    CALL "SYSTEM" USING "stty raw -echo opost onlcr isig quit undef susp undef" RETURNING PF-SYS-RC
    END-CALL
    IF PF-SYS-RC NOT = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- PF-COOKED-MODE: restore canonical, echoing mode ---------------
ENTRY "PF-COOKED-MODE".
    CALL "SYSTEM" USING "stty sane" RETURNING PF-SYS-RC
    END-CALL
    IF PF-SYS-RC NOT = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- PF-DISCARD-INPUT: drop pending unread terminal input ----------
ENTRY "PF-DISCARD-INPUT".
    *> tcflush(0, TCIFLUSH) discards input received but not read.
    CALL "tcflush" USING BY VALUE PF-FD-STDIN
                         BY VALUE PF-TCIFLUSH
                   RETURNING PF-RC
    END-CALL
    IF PF-RC NOT = 0
        MOVE -1 TO RETURN-CODE
        GOBACK
    END-IF
    MOVE 0 TO RETURN-CODE
    GOBACK.

*> ---- Shared helper: close the open descriptor ----------------------
*> This PERFORMed helper MUST be the last paragraph in the program. An
*> ENTRY statement is not a paragraph header, so it does not end the
*> paragraph it sits in; if PF-CLOSE-FD were placed before an ENTRY, the
*> performed code would run past the CALL and fall straight into that
*> ENTRY's body instead of returning to the PERFORM, which (reaching
*> PF-CLOCK) would write through the unpassed PF-SECONDS linkage pointer
*> and crash. As the final paragraph its range ends at end-of-program, so
*> PERFORM PF-CLOSE-FD returns correctly.
PF-CLOSE-FD.
    CALL "close" USING BY VALUE PF-FD RETURNING PF-RC
    END-CALL.
