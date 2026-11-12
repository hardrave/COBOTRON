*> cobol/copy/weight-loader.cpy
*> Caller-side record layouts for CALLs to the Weight_Loader
*> (cobol/weight-loader.cob, program-id WEIGHT-LOADER). COPY this into a
*> caller's WORKING-STORAGE to get the argument items the loader entries
*> expect. These are plain record descriptions only: there are no CALL
*> statements here. The loader reaches glibc only through the Platform
*> wrapper and OpenBLAS only through the BLAS wrapper, so this copybook is
*> not an FFI bridge (the FFI_Audit enforces that).
*>
*> Type notes (tech.md legend): USAGE POINTER is a native 8-byte address
*> (C void *); BINARY-LONG is a native-endian 4-byte signed int (C int);
*> BINARY-DOUBLE UNSIGNED is a native-endian 8-byte unsigned int (C
*> uint64_t / size_t), wide enough for the tensor offsets of the 4.9 GB
*> weight file. The WL- prefix keeps these names clear of reserved words.
*>
*> ---- Load_Operation parameters -------------------------------------
*> WL-PATH-PTR : in  - address of a NUL-terminated path to the weight file.
*> WL-DIAG     : out - diagnostics, meaningful only when WL-LOAD returns -1.
01 WL-PATH-PTR          USAGE POINTER.
01 WL-DIAG.
*>   WL-DIAG-CHECK    : the failing check name, e.g. "header_checksum".
   05 WL-DIAG-CHECK     PIC X(16).
*>   WL-DIAG-INDEX    : offending directory entry index for the directory
*>                      checks, otherwise -1.
   05 WL-DIAG-INDEX     BINARY-LONG.
*>   WL-DIAG-CONST    : first differing constant name (architecture check),
*>                      otherwise spaces.
   05 WL-DIAG-CONST     PIC X(24).
*>   WL-DIAG-STORED   : the stored header_checksum (header_checksum fail).
   05 WL-DIAG-STORED    BINARY-DOUBLE UNSIGNED.
*>   WL-DIAG-COMPUTED : the computed header_checksum (header_checksum fail).
   05 WL-DIAG-COMPUTED  BINARY-DOUBLE UNSIGNED.

*> ---- Tensor_Pointer_Operation parameters ---------------------------
*> WL-TENSOR-NAME    : in  - tensor name, space-padded; the loader matches
*>                     it to the NUL-padded directory name.
*> WL-TENSOR-POINTER : out - first byte of the tensor, or NULL on no match.
*> WL-TENSOR-DIM0    : out - rows / element count, or 0.
*> WL-TENSOR-DIM1    : out - columns, or 0 for a 1-D tensor.
01 WL-TENSOR-NAME       PIC X(64).
01 WL-TENSOR-POINTER    USAGE POINTER.
01 WL-TENSOR-DIM0       BINARY-LONG.
01 WL-TENSOR-DIM1       BINARY-LONG.
*> ---- Header_Scalars accessor parameter (M5, additive) --------------
*> WL-SCALARS : out - the six validated header scalars the forward pass
*> needs, filled by CALL "WL-HEADER-SCALARS" USING WL-SCALARS after a
*> successful WL-LOAD. When no load is active the accessor returns -1 and
*> leaves this record untouched. The five rope/eps values are COMP-2 (C
*> double, f64) copied bit-for-bit from the header fields; WL-S-ROPE-ORIG-MAX
*> is BINARY-LONG (C int) copied from the i32 original_max_position field.
*> Purely additive: the three M3 records above are unchanged.
01 WL-SCALARS.
   05 WL-S-RMS-NORM-EPS    COMP-2.
   05 WL-S-ROPE-THETA      COMP-2.
   05 WL-S-ROPE-FACTOR     COMP-2.
   05 WL-S-ROPE-LOW-FREQ   COMP-2.
   05 WL-S-ROPE-HIGH-FREQ  COMP-2.
   05 WL-S-ROPE-ORIG-MAX   BINARY-LONG.
