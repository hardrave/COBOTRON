*> cobol/copy/blas.cpy
*> Caller-side record layouts for CALLs to the BLAS wrapper (cobol/blas.cob).
*> COPY this into a caller's WORKING-STORAGE to get the argument items the
*> wrapper entries expect. These are plain record descriptions only: there
*> are no CALL statements here, because the wrapper is the one and only
*> bridge to OpenBLAS (the FFI_Audit enforces that).
*>
*> The matrices and vectors themselves (W, x, y, A, B, C) are sized by the
*> caller and are not described here; W/A/B/C are passed as a USAGE POINTER
*> (an address inside the mapped weight file in the real runtime), and x/y
*> are passed as the caller's own COMP-1 groups.
*>
*> USAGE POINTER is a native 8-byte address (C void *); BINARY-LONG is a
*> native-endian 4-byte signed int (C int). The BL- prefix keeps these data
*> names clear of COBOL reserved words such as SIZE, VALUE and ADDRESS.
01 BL-W-PTR    USAGE POINTER.
01 BL-A-PTR    USAGE POINTER.
01 BL-B-PTR    USAGE POINTER.
01 BL-C-PTR    USAGE POINTER.
01 BL-M        BINARY-LONG.
01 BL-K        BINARY-LONG.
01 BL-N        BINARY-LONG.
01 BL-THREADS  BINARY-LONG.
