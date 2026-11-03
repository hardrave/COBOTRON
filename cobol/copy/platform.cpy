*> cobol/copy/platform.cpy
*> Caller-side record layouts for CALLs to the platform wrapper
*> (cobol/platform.cob). COPY this into a caller's WORKING-STORAGE to get
*> the argument items the wrapper entries expect. These are plain record
*> descriptions only: there are no CALL statements here, because the
*> wrapper is the one and only bridge to glibc (the FFI_Audit enforces it).
*>
*> This copybook holds the items for the file-mapping operations and, since
*> task 3.2, the clock, output and terminal operations.
*>
*> USAGE POINTER is a native 8-byte address (C void *); BINARY-DOUBLE
*> UNSIGNED is a native-endian 8-byte unsigned integer (C size_t), wide
*> enough for the 4.9 GB weight file whose length does not fit in 32 bits.
*> The PF- prefix keeps these data names clear of COBOL reserved words such
*> as SIZE, OFF, VALUE and ADDRESS.
*>
*> ---- Map_File_Operation / Unmap_File_Operation parameters ----------
*> PF-PATH-PTR : in  - address of a NUL-terminated file path.
*> PF-MAP-PTR  : out - start of the mapping (in to Unmap_File_Operation).
*> PF-MAP-LEN  : out - mapped byte length  (in to Unmap_File_Operation).
01 PF-PATH-PTR   USAGE POINTER.
01 PF-MAP-PTR    USAGE POINTER.
01 PF-MAP-LEN    BINARY-DOUBLE UNSIGNED.

*> ---- Clock_Operation parameter -------------------------------------
*> PF-SECONDS : out - monotonic clock reading in seconds. COMP-2 is a C
*> double (8 bytes); the wrapper writes tv_sec + tv_nsec/1e9 here.
01 PF-SECONDS         COMP-2.

*> ---- Is_TTY_Operation parameter ------------------------------------
*> PF-IS-TTY-RESULT : out - 1 when stdout is a terminal, 0 otherwise.
01 PF-IS-TTY-RESULT   BINARY-LONG.

*> ---- Terminal_Size_Operation parameters ----------------------------
*> PF-ROWS : out - terminal height in character rows.
*> PF-COLS : out - terminal width in character columns.
01 PF-ROWS            BINARY-LONG.
01 PF-COLS            BINARY-LONG.
