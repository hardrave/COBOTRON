*> Throwaway spike: can GnuCOBOL call OpenBLAS and glibc directly?
*> Build and run: see spikes/NOTES.md.
IDENTIFICATION DIVISION.
PROGRAM-ID. SPIKE-FFI.

DATA DIVISION.
WORKING-STORAGE SECTION.
*> ---- BLAS data ------------------------------------------------------
*> COMP-1 is a native 4-byte IEEE float (C float).
*> A is 2x3, stored row-major: [1 2 3 / 4 5 6]. x = [1 0.5 -1].
*> Expected y = A x = [-1, 0.5].
01 SP-A.
   05 SP-A-EL           COMP-1 OCCURS 6 TIMES.
01 SP-X.
   05 SP-X-EL           COMP-1 OCCURS 3 TIMES.
01 SP-Y.
   05 SP-Y-EL           COMP-1 OCCURS 2 TIMES.
01 SP-ALPHA             COMP-1.
01 SP-BETA              COMP-1.
*> BINARY-LONG is a native-endian 4-byte signed int (C int).
*> (Plain BINARY/COMP with a PIC is big-endian in GnuCOBOL; do not use it
*> for C interop.)
01 SP-M                 BINARY-LONG VALUE 3.
01 SP-N                 BINARY-LONG VALUE 2.
01 SP-LDA               BINARY-LONG VALUE 3.
01 SP-INCX              BINARY-LONG VALUE 1.
01 SP-INCY              BINARY-LONG VALUE 1.
01 SP-TRANS-T           PIC X VALUE "T".
01 SP-CBLAS-ROWMAJOR    BINARY-LONG VALUE 101.
01 SP-CBLAS-NOTRANS     BINARY-LONG VALUE 111.
01 SP-I                 BINARY-LONG.
01 SP-EDIT              PIC -(4)9.9(6).

*> ---- glibc data -----------------------------------------------------
*> Z"..." is a literal with a trailing NUL byte, i.e. a C string.
01 PL-PATH              PIC X(14) VALUE Z"/etc/hostname".
01 PL-BIG-PATH          PIC X(48)
                        VALUE Z"models/Llama-3.2-1B-Instruct/model.safetensors".
01 PL-O-RDONLY          BINARY-LONG VALUE 0.
01 PL-PROT-READ         BINARY-LONG VALUE 1.
01 PL-MAP-PRIVATE       BINARY-LONG VALUE 2.
01 PL-CLOCK-MONOTONIC   BINARY-LONG VALUE 1.
01 PL-FD                BINARY-LONG.
01 PL-RC                BINARY-LONG.
01 PL-NULL-PTR          USAGE POINTER VALUE NULL.
01 PL-MAP-PTR           USAGE POINTER.
01 PL-WALK-PTR          USAGE POINTER.
01 PL-MAP-FAILED        USAGE POINTER.
01 PL-OFFSET            BINARY-DOUBLE VALUE 0.
01 PL-LEN               BINARY-DOUBLE UNSIGNED.
01 PL-SKIP              BINARY-DOUBLE.
*> struct stat on x86-64 glibc: 144 bytes, st_size is an int64 at offset 48.
01 PL-STAT.
   05 FILLER            PIC X(48).
   05 PL-ST-SIZE        BINARY-DOUBLE.
   05 FILLER            PIC X(88).
*> struct timespec: two int64 (tv_sec, tv_nsec).
01 PL-TS1.
   05 PL-TS1-SEC        BINARY-DOUBLE.
   05 PL-TS1-NSEC       BINARY-DOUBLE.
01 PL-TS2.
   05 PL-TS2-SEC        BINARY-DOUBLE.
   05 PL-TS2-NSEC       BINARY-DOUBLE.
01 PL-DELTA-NS          BINARY-DOUBLE.
01 PL-NUM               PIC -(19)9.
01 PL-BYTE              PIC ZZ9.
01 PL-RAW-MSG           PIC X(25) VALUE "RAW write(1) after fflush".
01 PL-RAW-NL            PIC X VALUE X"0A".
01 PL-RAW-LEN           BINARY-DOUBLE VALUE 25.
01 PL-ONE-LEN           BINARY-DOUBLE VALUE 1.
01 PL-STDOUT-FD         BINARY-LONG VALUE 1.

LINKAGE SECTION.
*> No storage of its own; SET ADDRESS OF points it at the mmap'ed bytes.
01 PL-MAPPED            PIC X(4096).
01 PL-U64               BINARY-DOUBLE UNSIGNED.

PROCEDURE DIVISION.
MAIN.
    PERFORM BLAS-FORTRAN
    PERFORM BLAS-CBLAS
    PERFORM GLIBC-MMAP
    PERFORM GLIBC-MMAP-BIG
    PERFORM GLIBC-CLOCK
    PERFORM GLIBC-FLUSH
    *> CALL without RETURNING leaves the C return value in RETURN-CODE,
    *> and STOP RUN exits with RETURN-CODE. Reset it.
    MOVE 0 TO RETURN-CODE
    STOP RUN.

SET-INPUTS.
    MOVE 1 TO SP-A-EL(1)  MOVE 2 TO SP-A-EL(2)  MOVE 3 TO SP-A-EL(3)
    MOVE 4 TO SP-A-EL(4)  MOVE 5 TO SP-A-EL(5)  MOVE 6 TO SP-A-EL(6)
    MOVE 1 TO SP-X-EL(1)  MOVE 0.5 TO SP-X-EL(2)  MOVE -1 TO SP-X-EL(3)
    MOVE 1 TO SP-ALPHA
    MOVE 0 TO SP-BETA
    *> Sentinel so we can tell "BLAS never wrote y" from a wrong answer.
    MOVE 99 TO SP-Y-EL(1)  MOVE 99 TO SP-Y-EL(2).

SHOW-Y.
    PERFORM VARYING SP-I FROM 1 BY 1 UNTIL SP-I > 2
        MOVE SP-Y-EL(SP-I) TO SP-EDIT
        DISPLAY "  y(" SP-I ") = " SP-EDIT
    END-PERFORM.

BLAS-FORTRAN.
    *> Fortran interface: every argument by reference.
    *> Fortran is column-major, so the row-major 2x3 A is a column-major
    *> 3x2 matrix (lda 3); y = A x is then sgemv('T', m=3, n=2).
    PERFORM SET-INPUTS
    CALL "sgemv_" USING BY REFERENCE SP-TRANS-T SP-M SP-N
                        SP-ALPHA SP-A SP-LDA SP-X SP-INCX
                        SP-BETA SP-Y SP-INCY
                  RETURNING OMITTED
    END-CALL
    DISPLAY "sgemv_ (Fortran ABI, all BY REFERENCE), expect -1, 0.5:"
    PERFORM SHOW-Y.

BLAS-CBLAS.
    *> CBLAS interface: ints and floats by value, arrays by reference.
    *> Kept to document the failure: cobc calls through an unprototyped
    *> declaration, so the float BY VALUE is promoted to double.
    PERFORM SET-INPUTS
    CALL "cblas_sgemv" USING BY VALUE SP-CBLAS-ROWMAJOR SP-CBLAS-NOTRANS
                             SP-N SP-M SP-ALPHA
                             BY REFERENCE SP-A
                             BY VALUE SP-LDA
                             BY REFERENCE SP-X
                             BY VALUE SP-INCX SP-BETA
                             BY REFERENCE SP-Y
                             BY VALUE SP-INCY
                       RETURNING OMITTED
    END-CALL
    DISPLAY "cblas_sgemv (float alpha/beta BY VALUE), expect -1, 0.5:"
    PERFORM SHOW-Y.

GLIBC-MMAP.
    CALL "open" USING BY REFERENCE PL-PATH BY VALUE PL-O-RDONLY
                RETURNING PL-FD
    END-CALL
    MOVE PL-FD TO PL-NUM
    DISPLAY "open(/etc/hostname) fd =" PL-NUM
    IF PL-FD < 0
        DISPLAY "open failed" UPON SYSERR
        STOP RUN
    END-IF

    CALL "fstat" USING BY VALUE PL-FD BY REFERENCE PL-STAT
                 RETURNING PL-RC
    END-CALL
    MOVE PL-RC TO PL-NUM
    DISPLAY "fstat rc =" PL-NUM
    MOVE PL-ST-SIZE TO PL-NUM
    DISPLAY "st_size  =" PL-NUM
    MOVE PL-ST-SIZE TO PL-LEN

    *> SIZE 8: without it cobc passes every BY VALUE integer as a 32-bit
    *> int, which would truncate size_t / off_t arguments.
    CALL "mmap" USING BY VALUE PL-NULL-PTR
                      BY VALUE UNSIGNED SIZE 8 PL-LEN
                      BY VALUE PL-PROT-READ PL-MAP-PRIVATE PL-FD
                      BY VALUE SIZE 8 PL-OFFSET
                RETURNING PL-MAP-PTR
    END-CALL
    PERFORM CHECK-MAP
    DISPLAY "mmap ok, address " PL-MAP-PTR

    SET ADDRESS OF PL-MAPPED TO PL-MAP-PTR
    DISPLAY "first bytes as text: [" PL-MAPPED(1:PL-ST-SIZE) "]"
    DISPLAY "first bytes as decimal:" WITH NO ADVANCING
    PERFORM VARYING SP-I FROM 1 BY 1
            UNTIL SP-I > PL-ST-SIZE OR SP-I > 16
        COMPUTE PL-BYTE = FUNCTION ORD(PL-MAPPED(SP-I:1)) - 1
        DISPLAY " " PL-BYTE WITH NO ADVANCING
    END-PERFORM
    DISPLAY " "
    PERFORM UNMAP-CLOSE.

GLIBC-MMAP-BIG.
    *> Same thing on a file larger than 2^31 bytes, reading the u64 at
    *> offset 0 (safetensors header length) and the last 4 bytes.
    CALL "open" USING BY REFERENCE PL-BIG-PATH BY VALUE PL-O-RDONLY
                RETURNING PL-FD
    END-CALL
    IF PL-FD < 0
        DISPLAY "big file: not found, skipped"
        EXIT PARAGRAPH
    END-IF
    CALL "fstat" USING BY VALUE PL-FD BY REFERENCE PL-STAT
                 RETURNING PL-RC
    END-CALL
    MOVE PL-ST-SIZE TO PL-LEN PL-NUM
    DISPLAY "big file st_size =" PL-NUM
    CALL "mmap" USING BY VALUE PL-NULL-PTR
                      BY VALUE UNSIGNED SIZE 8 PL-LEN
                      BY VALUE PL-PROT-READ PL-MAP-PRIVATE PL-FD
                      BY VALUE SIZE 8 PL-OFFSET
                RETURNING PL-MAP-PTR
    END-CALL
    PERFORM CHECK-MAP
    SET ADDRESS OF PL-U64 TO PL-MAP-PTR
    MOVE PL-U64 TO PL-NUM
    DISPLAY "big file u64 at offset 0 =" PL-NUM
    *> Pointer arithmetic is 64-bit: SET ... UP BY moves the address.
    COMPUTE PL-SKIP = PL-ST-SIZE - 4
    SET PL-WALK-PTR TO PL-MAP-PTR
    SET PL-WALK-PTR UP BY PL-SKIP
    SET ADDRESS OF PL-MAPPED TO PL-WALK-PTR
    DISPLAY "big file last 4 bytes:" WITH NO ADVANCING
    PERFORM VARYING SP-I FROM 1 BY 1 UNTIL SP-I > 4
        COMPUTE PL-BYTE = FUNCTION ORD(PL-MAPPED(SP-I:1)) - 1
        DISPLAY " " PL-BYTE WITH NO ADVANCING
    END-PERFORM
    DISPLAY " "
    PERFORM UNMAP-CLOSE.

CHECK-MAP.
    *> MAP_FAILED is (void *) -1: all bits set.
    SET PL-MAP-FAILED TO NULL
    SET PL-MAP-FAILED DOWN BY 1
    IF PL-MAP-PTR = PL-MAP-FAILED OR PL-MAP-PTR = NULL
        DISPLAY "mmap failed" UPON SYSERR
        MOVE 1 TO RETURN-CODE
        STOP RUN
    END-IF.

UNMAP-CLOSE.
    CALL "munmap" USING BY VALUE PL-MAP-PTR
                        BY VALUE UNSIGNED SIZE 8 PL-LEN
                  RETURNING PL-RC
    END-CALL
    MOVE PL-RC TO PL-NUM
    DISPLAY "munmap rc =" PL-NUM
    CALL "close" USING BY VALUE PL-FD RETURNING PL-RC
    END-CALL.

GLIBC-CLOCK.
    CALL "clock_gettime" USING BY VALUE PL-CLOCK-MONOTONIC
                               BY REFERENCE PL-TS1
                         RETURNING PL-RC
    END-CALL
    PERFORM BLAS-FORTRAN
    CALL "clock_gettime" USING BY VALUE PL-CLOCK-MONOTONIC
                               BY REFERENCE PL-TS2
                         RETURNING PL-RC
    END-CALL
    MOVE PL-RC TO PL-NUM
    DISPLAY "clock_gettime rc =" PL-NUM
    MOVE PL-TS1-SEC TO PL-NUM
    DISPLAY "t1 sec  =" PL-NUM
    MOVE PL-TS1-NSEC TO PL-NUM
    DISPLAY "t1 nsec =" PL-NUM
    COMPUTE PL-DELTA-NS = (PL-TS2-SEC - PL-TS1-SEC) * 1000000000
                        + (PL-TS2-NSEC - PL-TS1-NSEC)
    MOVE PL-DELTA-NS TO PL-NUM
    DISPLAY "t2 - t1 around one sgemv_ (ns) =" PL-NUM.

GLIBC-FLUSH.
    *> A DISPLAY WITH NO ADVANCING stays in the stdio buffer. fflush(NULL)
    *> pushes it out, so on a pipe it must appear before the raw write(2).
    *> BY VALUE 0 is a C null pointer constant and matches fflush(FILE *)
    *> without a compiler warning (a POINTER item does not).
    DISPLAY "NO ADVANCING text then fflush -> " WITH NO ADVANCING
    CALL "fflush" USING BY VALUE 0 RETURNING PL-RC
    END-CALL
    CALL "write" USING BY VALUE PL-STDOUT-FD BY REFERENCE PL-RAW-MSG
                       BY VALUE SIZE 8 PL-RAW-LEN
                 RETURNING OMITTED
    END-CALL
    CALL "write" USING BY VALUE PL-STDOUT-FD BY REFERENCE PL-RAW-NL
                       BY VALUE SIZE 8 PL-ONE-LEN
                 RETURNING OMITTED
    END-CALL
    MOVE PL-RC TO PL-NUM
    DISPLAY "fflush rc =" PL-NUM.
