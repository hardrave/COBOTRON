---
inclusion: fileMatch
fileMatchPattern: ["cobol/**", "tests/cobol/**", "Makefile"]
---

# Calling C libraries from COBOL

No C in this project. OpenBLAS and glibc get called straight from COBOL, but only in cobol/blas.cob and cobol/platform.cob. Everything else goes through their entries (list in docs/wrappers.md). The FFI audit checks this. Its exceptions are the M0 spike and the M1 toolchain test, don't add more without asking me.

Things we learned the hard way (details in spikes/NOTES.md):
- always compile with -fstatic-call
- BLAS only through sgemv_ / sgemm_, everything BY REFERENCE. No function that returns a float.
- size_t and off_t need BY VALUE SIZE 8, or they get cut to 32 bits
- every CALL to C has RETURNING (or RETURNING OMITTED), and MOVE 0 TO RETURN-CODE before STOP RUN
- mmap returns -1 on failure, not NULL
- strings for libc need a NUL at the end
- FD, SIZE, OFF, VALUE, ADDRESS are reserved words, use the BL- / PF- prefixes
- COBOL runs from one paragraph straight into the next. Every ENTRY ends with GOBACK and helper paragraphs go after all entries (this crashed PF-MAP-FILE in M2)
- row-major W times x = sgemv_ with 'T', M=k, N=n, lda=k