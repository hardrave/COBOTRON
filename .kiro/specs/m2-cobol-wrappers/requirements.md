# Requirements Document

## Introduction

M2 of the COBOTRON roadmap. M2 builds the two COBOL programs that are the only places in the whole project allowed to call a non-COBOL library. `cobol/blas.cob` wraps the OpenBLAS products the model needs and also reports the OpenBLAS thread count; `cobol/platform.cob` wraps the handful of glibc operations the runtime needs (map a file, read a monotonic clock, flush stdout, inspect and control the terminal, discard pending input). Every other COBOL program in later milestones calls these two wrappers instead of a C or Fortran symbol. M2 also provides two COBOL test drivers, the Makefile rules that build and run them, and a Python audit that keeps the project free of C source and free of stray library calls.

Milestone gate (from `roadmap.md`): `build/test-blas` and `build/test-platform` pass.

Facts that shape the requirements (from `spikes/NOTES.md` and the steering docs):

- cobc calls every external function without a C prototype. It writes `extern int f ()` and casts each argument itself, so the calling convention is COBOL's responsibility. All the rules below follow from that.
- OpenBLAS must be reached through the Fortran interface (`sgemv_`, `sgemm_`) with every argument BY REFERENCE. CBLAS and any BLAS function that returns a float or double are unusable from cobc, because a COMP-1 passed BY VALUE is promoted to double and a float return lands in the wrong register.
- Fortran BLAS is column-major. A row-major `n x k` matrix is the same memory as a column-major `k x n` matrix, so the row-major product `y = W x` is `sgemv_('T', k, n, 1.0, W, k, x, 1, 0.0, y, 1)`. Getting the transpose flag and the leading dimension right is the thing the BLAS tests must prove.
- Every 8-byte integer argument (`size_t`, `off_t`, `ssize_t`, `long`) passed BY VALUE must carry a `SIZE 8` phrase, or cobc cuts it to 32 bits. The converted Weight_File is 4,943,276,800 bytes, over 4 GiB, so the file mapper must handle lengths that do not fit in 32 bits.
- Every CALL to a C or Fortran symbol must use `RETURNING <item>` or `RETURNING OMITTED`, and a successful `STOP RUN` must first `MOVE 0 TO RETURN-CODE`, or the C return value leaks into the process exit status.
- `mmap` returns `MAP_FAILED` (all bits set) on failure, not a null pointer. The mapper must detect that distinct value.
- Terminal raw and cooked modes are set with the `stty` command through the COBOL `SYSTEM` built-in. `SYSTEM` is a COBOL statement, not a C library symbol, so it is permitted and the audit does not flag it.

Out of scope for M2: the Weight_Loader and the tensor directory it reads (M3), the tokenizer (M4), any transformer math beyond the raw products, and the streaming TUI that will use the terminal operations (M8). M2 provides and tests the wrappers; the callers come later.

## Glossary

- **Build_System**: the top-level `Makefile`, the entry point for every step.
- **BLAS_Wrapper**: the COBOL program `cobol/blas.cob`, program-id `BLAS`, the only program that calls OpenBLAS, including `sgemv_`, `sgemm_`, and `openblas_get_num_threads`. Its data names are prefixed `BL-`.
- **Platform_Wrapper**: the COBOL program `cobol/platform.cob`, program-id `PLATFORM`, the only program that calls glibc. Its data names are prefixed `PF-`.
- **Wrappers**: the BLAS_Wrapper and the Platform_Wrapper together.
- **Wrapper_Operation**: any one of the named operations a Wrapper exposes to its callers, each reached as a distinct entry point.
- **Wrapper_Allowlist**: the fixed set of Library_Symbol names each Wrapper is permitted to CALL. The BLAS_Wrapper may call only `sgemv_`, `sgemm_`, and `openblas_get_num_threads`; the Platform_Wrapper may call only `open`, `close`, `fstat`, `mmap`, `munmap`, `clock_gettime`, `fflush`, `isatty`, `ioctl`, and `tcflush`.
- **Dynamic_Call**: a COBOL `CALL identifier` statement whose target is a data item rather than a quoted literal, so the called name is chosen at run time and cannot be read from the source text.
- **GEMV_Operation**: the BLAS_Wrapper operation that computes the matrix-vector product `y = W x`, where `W` is a row-major float32 matrix of `n` rows and `k` columns supplied as a POINTER, `x` is a float32 vector of length `k`, and `y` is a float32 vector of length `n`.
- **GEMM_Operation**: the BLAS_Wrapper operation that computes the matrix-matrix product `C = A B`, where `A` is a row-major float32 matrix of `m` rows and `k` columns, `B` is a row-major float32 matrix of `k` rows and `n` columns, and `C` is a row-major float32 matrix of `m` rows and `n` columns.
- **Map_File_Operation**: the Platform_Wrapper operation that opens a file read-only, reads its length, and maps the whole file read-only into memory, returning a POINTER to the mapping and the mapped length.
- **Unmap_File_Operation**: the Platform_Wrapper operation that releases a mapping created by the Map_File_Operation, given the same POINTER and length.
- **Clock_Operation**: the Platform_Wrapper operation that reads the monotonic clock and returns the elapsed time as a COMP-2 count of seconds.
- **Flush_Operation**: the Platform_Wrapper operation that flushes all buffered standard output.
- **Is_TTY_Operation**: the Platform_Wrapper operation that reports whether standard output is connected to a terminal.
- **Terminal_Size_Operation**: the Platform_Wrapper operation that reports the row count and column count of the controlling terminal.
- **Raw_Mode_Operation**: the Platform_Wrapper operation that puts the terminal into raw mode (no line buffering, no echo).
- **Cooked_Mode_Operation**: the Platform_Wrapper operation that restores the terminal to cooked (canonical, echoing) mode.
- **Discard_Input_Operation**: the Platform_Wrapper operation that discards any terminal input that has arrived but not been read.
- **Thread_Count_Operation**: the BLAS_Wrapper operation that returns the number of threads OpenBLAS is configured to use. Its data names are prefixed `BL-`.
- **Result_Code**: the value a Wrapper_Operation leaves in RETURN-CODE: 0 on success, -1 on invalid arguments or on a failed system or library call.
- **BLAS_Test**: the COBOL test driver `tests/cobol/test-blas.cob`, built to `build/test-blas`, that exercises the BLAS_Wrapper, including the Thread_Count_Operation. On success it prints `BLAS TESTS: all passed` and exits with status 0.
- **Platform_Test**: the COBOL test driver `tests/cobol/test-platform.cob`, built to `build/test-platform`, that exercises the Platform_Wrapper. On success it prints `PLATFORM TESTS: all passed` and exits with status 0.
- **FFI_Audit**: the Python program `tests/python/test_ffi_audit.py` that walks the repository and fails if any C source is present or if any COBOL file other than a Wrapper calls a C or Fortran library symbol. On success it prints `FFI-AUDIT TESTS: all passed` and exits with status 0.
- **Library_Symbol**: the name of a function in OpenBLAS or glibc that COBOL reaches with a CALL to a lowercase literal, such as `sgemv_`, `sgemm_`, `open`, `fstat`, `mmap`, `munmap`, `close`, `clock_gettime`, `fflush`, `isatty`, `ioctl`, `openblas_get_num_threads`.
- **M2_Test_Suite**: the M2 tests run by the `test-m2` target: the BLAS_Test, the Platform_Test and the FFI_Audit. The `test` target runs the M2_Test_Suite together with the preserved M1 test suite.

## Requirements

### Requirement 1: Matrix-vector product through OpenBLAS

**User Story:** As a COBOL program that applies a weight matrix, I want one wrapper call that computes `y = W x` for a row-major float32 matrix, so that I never touch the BLAS calling convention myself.

#### Acceptance Criteria

1. WHEN the GEMV_Operation is called with a POINTER to a row-major float32 matrix `W` of `n` rows and `k` columns, a float32 vector `x` of length `k`, a float32 vector `y` of length `n`, and the integers `n` and `k` as BINARY-LONG items with `n` in the range 1 to 128256 and `k` in the range 1 to 128256, THE BLAS_Wrapper SHALL set each element `y[i]` for `i` from 1 to `n` to the sum over `j` from 1 to `k` of `W[i,j] * x[j]`, and set the Result_Code to 0.
2. THE BLAS_Wrapper SHALL compute the GEMV_Operation by calling `sgemv_` through the Fortran interface with every argument passed BY REFERENCE, with the transpose flag set so that the row-major `n x k` matrix `W` is read correctly, and with the leading dimension equal to `k`.
3. WHEN the GEMV_Operation is called with inputs for which every product `W[i,j] * x[j]` and every partial sum is exactly representable in float32, THE BLAS_Wrapper SHALL produce each `y[i]` bit-identical to the hand-computed float32 value with no rounding difference.
4. WHEN the GEMV_Operation is called with finite float32 inputs each drawn from a sane range such as [-1.0, 1.0] and within the bounds of criterion 1, THE BLAS_Wrapper SHALL produce a `y` that matches the float32 numpy reference computed for the same `W`, `x`, `n`, and `k` under a numpy `allclose` comparison whose absolute tolerance is scaled to the accumulation length `k` (so that elements near zero are compared by absolute tolerance rather than relative error) and whose relative tolerance is 1e-4, and set the Result_Code to 0.
5. WHEN the GEMV_Operation runs with `OPENBLAS_NUM_THREADS` set to 1 and again with it set to 4 for the same inputs, THE BLAS_Wrapper SHALL produce bit-identical `y` values and the same Result_Code under both settings.
6. IF the GEMV_Operation is called with `n` less than 1, with `n` greater than 128256, with `k` less than 1, with `k` greater than 128256, or with a null POINTER for `W`, `x`, or `y`, THEN THE BLAS_Wrapper SHALL set the Result_Code to -1, leave the caller's `y` vector unchanged, make no call to `sgemv_`, and indicate the failure to the caller through the Result_Code.

### Requirement 2: Matrix-matrix product through OpenBLAS

**User Story:** As a test author, I want a wrapper call that computes `C = A B` for row-major float32 matrices, so that the `sgemm_` calling convention is proven the same way the matrix-vector one is.

#### Acceptance Criteria

1. WHEN the GEMM_Operation is called with a row-major float32 matrix `A` of `m` rows and `k` columns, a row-major float32 matrix `B` of `k` rows and `n` columns, a row-major float32 output matrix `C` of `m` rows and `n` columns, and the integers `m`, `k` and `n` as BINARY-LONG items each in the range 1 to 128256 inclusive, THE BLAS_Wrapper SHALL set each element `C[i,j]` to the sum over `p` from 1 to `k` of `A[i,p] * B[p,j]`, and set the Result_Code to 0.
2. THE BLAS_Wrapper SHALL compute the GEMM_Operation by calling `sgemm_` through the Fortran interface with every argument passed BY REFERENCE, with transpose flags and leading dimensions set so that `A`, `B` and `C` are all read and written as row-major matrices.
3. WHEN the GEMM_Operation is called with inputs for which every product and partial sum is exactly representable in float32, THE BLAS_Wrapper SHALL produce each `C[i,j]` equal to the hand-computed value with no rounding difference.
4. WHEN the GEMM_Operation is called with finite float32 inputs each drawn from a sane range such as [-1.0, 1.0], THE BLAS_Wrapper SHALL produce a `C` that matches the float32 numpy reference computed for the same inputs under a numpy `allclose` comparison whose absolute tolerance is scaled to the accumulation length `k` (so that elements near zero are compared by absolute tolerance rather than relative error) and whose relative tolerance is 1e-4, and set the Result_Code to 0.
5. IF the GEMM_Operation is called with any of `m`, `k` or `n` less than 1 or greater than 128256, THEN THE BLAS_Wrapper SHALL set the Result_Code to -1, leave the caller's `C` matrix unchanged, and make no call to `sgemm_`.

### Requirement 3: Transpose and shape sensitivity of the BLAS products

**User Story:** As the developer, I want the BLAS tests to fail if the transpose flag or the leading dimension is wrong, so that a silently transposed matrix cannot pass as correct.

#### Acceptance Criteria

1. THE BLAS_Test SHALL call the GEMV_Operation with a matrix `W` whose row count `n` and column count `k` are each at least 2 and differ from each other (`n ≠ k`) and whose transpose `W^T` is not equal to `W`, with expected `y` values written as float32 literals in the test source, and SHALL fail if any `y[i]` differs from its expected literal by more than an absolute tolerance of 1e-5.
2. THE BLAS_Test SHALL include at least one GEMV_Operation case constructed so that interpreting the matrix as its transpose would change at least one output element `y[i]` by at least 1.0, which exceeds the 1e-5 pass tolerance, so that a wrong transpose flag produces a detectable failure.
3. THE BLAS_Test SHALL call the GEMM_Operation with a case where `m`, `k` and `n` are each at least 2 and pairwise different and where `A B` differs from any product obtained by transposing `A` or `B` by at least 1.0 in at least one element, with expected `C` values written as float32 literals in the test source, and SHALL fail if any `C[i,j]` differs from its expected literal by more than an absolute tolerance of 1e-5.
4. WHEN the BLAS_Test calls the GEMV_Operation and the GEMM_Operation with invalid arguments as described in Requirement 1 criterion 6 and Requirement 2 criterion 5, THE BLAS_Test SHALL verify that the Result_Code is -1 and that every element of the pre-filled output buffer is byte-for-byte unchanged from its pre-call value.
5. THE BLAS_Test SHALL call the Thread_Count_Operation with `OPENBLAS_NUM_THREADS` set to a known value and confirm the reported count equals that value.
6. IF the GEMV_Operation does not produce bit-identical `y` values under `OPENBLAS_NUM_THREADS` of 1 versus 4, THEN THE BLAS_Test SHALL report the discrepancy as a failure naming both results, and SHALL NOT widen the comparison tolerance to make the case pass.
7. WHEN every BLAS_Test case passes, THE BLAS_Test SHALL print `BLAS TESTS: all passed` as its final line and exit with status 0, both when standard output is a terminal and when it is a pipe.
8. IF any BLAS_Test case fails, THEN THE BLAS_Test SHALL print one line per failing case naming the case, the expected value and the actual value, SHALL omit the `BLAS TESTS: all passed` line, and SHALL exit with a non-zero status.

### Requirement 4: Mapping a file read-only

**User Story:** As a COBOL program that reads a large weight file, I want a wrapper that maps a file read-only and gives me a pointer and a length, so that I can read the file through memory without a size limit.

#### Acceptance Criteria

1. WHEN the Map_File_Operation is called with a NUL-terminated file path that names a readable regular file of one or more bytes, THE Platform_Wrapper SHALL open the file read-only, read its length, map the whole file read-only, close the file descriptor, set the caller's POINTER to the start of the mapping, set the caller's length item to the file's byte length, and set the Result_Code to 0.
2. THE Platform_Wrapper SHALL pass every length and offset argument wider than 32 bits to the mapping system calls with an 8-byte width, so that a file larger than 4,294,967,295 bytes is mapped in full.
3. WHEN the Map_File_Operation maps a file whose length exceeds 4,294,967,295 bytes, THE Platform_Wrapper SHALL set the caller's length item to the true byte length and return a POINTER through which the file's last byte is readable without fault.
4. THE Platform_Wrapper SHALL maintain an internal table recording the POINTER and length of each mapping created by a successful Map_File_Operation, and SHALL close the file descriptor immediately after a successful mmap so that no descriptor stays open for the life of the mapping.
5. IF the Map_File_Operation is called with a null path POINTER, with a path that names no existing file, with a path that names a non-regular file such as a directory, or with a path whose file cannot be opened for reading, THEN THE Platform_Wrapper SHALL set the Result_Code to -1, close any file it opened, and leave the caller's POINTER and length items unchanged.
6. IF the mapping system call reports failure, THEN THE Platform_Wrapper SHALL detect the `MAP_FAILED` result as distinct from a null POINTER, set the Result_Code to -1, close any file it opened, and leave the caller's POINTER and length items unchanged.
7. IF the Map_File_Operation is called with a path that names a readable regular file of zero bytes, THEN THE Platform_Wrapper SHALL set the Result_Code to -1, close any file it opened, and leave the caller's POINTER and length items unchanged.
8. WHEN the Unmap_File_Operation is called with a POINTER and length that match an entry in that table, THE Platform_Wrapper SHALL release that mapping, remove the entry, and set the Result_Code to 0.
9. IF the Unmap_File_Operation is called with a POINTER and length that match no entry in the table, THEN THE Platform_Wrapper SHALL set the Result_Code to -1 and release no mapping.

### Requirement 5: Monotonic clock

**User Story:** As the benchmark code in a later milestone, I want a wrapper that reads a monotonic clock in seconds, so that I can time work without the clock ever running backward.

#### Acceptance Criteria

1. WHEN the Clock_Operation is called, THE Platform_Wrapper SHALL read the monotonic clock and set the caller's COMP-2 item to the clock's time in seconds, computed as whole seconds plus nanoseconds divided by 1,000,000,000, and set the Result_Code to 0.
2. WHEN the Clock_Operation is called twice within the same process run, THE Platform_Wrapper SHALL set the COMP-2 item of the second successful call to a value greater than or equal to the COMP-2 item of the first successful call, and set the Result_Code of the second call to 0.
3. IF the underlying clock call reports failure, THEN THE Platform_Wrapper SHALL set the Result_Code to -1 and leave the caller's COMP-2 item unchanged.
4. THE Platform_Wrapper SHALL read the monotonic clock without calling any C function that returns a float or double value.

### Requirement 6: Flushing standard output and detecting a terminal

**User Story:** As the streaming output code in a later milestone, I want wrappers to flush stdout and to tell me whether stdout is a terminal, so that tokens appear immediately and the program can choose plain or terminal-aware output.

#### Acceptance Criteria

1. WHEN the Flush_Operation is called and the flush completes successfully, THE Platform_Wrapper SHALL flush all buffered standard output so that every character displayed before the call is written to the underlying file, pipe, or terminal, and SHALL set the Result_Code to 0.
2. IF the Flush_Operation is called and the underlying flush reports a failure, THEN THE Platform_Wrapper SHALL set the Result_Code to -1, and SHALL leave the caller's other result items unchanged.
3. WHEN a program displays text with no trailing newline, calls the Flush_Operation, and its standard output is a pipe, THE Platform_Wrapper SHALL cause all of that text to reach the read end of the pipe before the program performs any later output.
4. WHEN the Is_TTY_Operation is called and standard output is connected to a terminal, THE Platform_Wrapper SHALL set the caller's result item to a fixed non-zero value that indicates a terminal, and SHALL set the Result_Code to 0.
5. WHEN the Is_TTY_Operation is called and standard output is a pipe or a regular file, THE Platform_Wrapper SHALL set the caller's result item to 0 to indicate not a terminal, and SHALL set the Result_Code to 0.

### Requirement 7: Terminal size, mode and input control

**User Story:** As the terminal UI in a later milestone, I want wrappers to report the terminal size, switch between raw and cooked modes, and discard pending input, so that the UI can draw correctly and restore the terminal when it exits.

#### Acceptance Criteria

1. WHEN the Terminal_Size_Operation is called and standard output is connected to a terminal, THE Platform_Wrapper SHALL set the caller's row-count item and column-count item to the terminal's current size as positive integers (each in the range 1 to 65535) and set the Result_Code to 0.
2. IF the Terminal_Size_Operation is called and standard output is not connected to a terminal, THEN THE Platform_Wrapper SHALL set the Result_Code to -1 and leave the caller's row-count and column-count items unchanged.
3. IF the Terminal_Size_Operation is called and the terminal reports a size with a row count or column count of 0, THEN THE Platform_Wrapper SHALL set the Result_Code to -1 and leave the caller's row-count and column-count items unchanged.
4. WHEN the Raw_Mode_Operation is called, THE Platform_Wrapper SHALL put the terminal into raw mode using the `stty` command through the COBOL `SYSTEM` built-in, and set the Result_Code to 0 when the command reports an exit status of 0.
5. WHEN the Cooked_Mode_Operation is called, THE Platform_Wrapper SHALL restore the terminal to canonical, echoing mode using the `stty` command through the COBOL `SYSTEM` built-in, and set the Result_Code to 0 when the command reports an exit status of 0.
6. WHEN the Discard_Input_Operation is called and terminal input has arrived but not been read, THE Platform_Wrapper SHALL discard that pending terminal input and, when the discard completes without error, set the Result_Code to 0.
7. IF the `stty` command invoked by the Raw_Mode_Operation or the Cooked_Mode_Operation reports a non-zero exit status, THEN THE Platform_Wrapper SHALL set the Result_Code to -1 and leave the terminal mode unchanged from its state before the call.
8. IF the Discard_Input_Operation fails to discard pending terminal input, THEN THE Platform_Wrapper SHALL set the Result_Code to -1.

### Requirement 8: OpenBLAS thread count

**User Story:** As the developer, I want a wrapper that reports how many threads OpenBLAS will use, so that benchmarks can record the thread setting they ran under.

#### Acceptance Criteria

1. WHEN the Thread_Count_Operation is called and the thread count is obtained successfully, THE BLAS_Wrapper SHALL set the caller's BINARY-LONG item to the number of threads OpenBLAS is configured to use, expressed as an integer greater than or equal to 1, and set the Result_Code to 0.
2. WHEN the Thread_Count_Operation is called with `OPENBLAS_NUM_THREADS` set to 1, THE BLAS_Wrapper SHALL set the caller's BINARY-LONG item to 1 and set the Result_Code to 0.
3. WHEN the Thread_Count_Operation is called with `OPENBLAS_NUM_THREADS` set to 4, THE BLAS_Wrapper SHALL set the caller's BINARY-LONG item to 4 and set the Result_Code to 0.
4. THE BLAS_Wrapper SHALL obtain the thread count without calling any C function that returns a float or double value.
5. IF the Thread_Count_Operation cannot obtain a thread count greater than or equal to 1, THEN THE BLAS_Wrapper SHALL set the Result_Code to -1 and SHALL leave the caller's BINARY-LONG item unchanged.

### Requirement 9: Wrapper call convention

**User Story:** As a COBOL program that calls a wrapper, I want every wrapper to report success or failure in RETURN-CODE and never corrupt the process exit status, so that I can branch on the result and the program exits cleanly.

#### Acceptance Criteria

1. THE Wrappers SHALL set the Result_Code (RETURN-CODE) to exactly 0 on a successful operation and to exactly -1 on invalid arguments or on a failed system or library call, and SHALL use no other Result_Code value.
2. THE Wrappers SHALL end every CALL to a Library_Symbol with a `RETURNING` phrase or `RETURNING OMITTED`, so that no Library_Symbol return value is left in RETURN-CODE by accident.
3. IF a Wrapper_Operation receives invalid arguments or its system or library call fails, THEN THE Wrappers SHALL set the Result_Code to -1 and SHALL leave all wrapper output parameters unchanged from their values at entry to the Wrapper_Operation.
4. WHEN a program calls a Wrapper_Operation that succeeds, then moves 0 to RETURN-CODE and stops, THE program SHALL exit with process status 0.
5. WHEN the BLAS_Test or the Platform_Test calls a Wrapper_Operation that is not a deliberate invalid-argument case, THE test SHALL read the Result_Code and SHALL record the case as a failure of the operation under test if the Result_Code is not 0.
6. WHEN the BLAS_Test or the Platform_Test calls a Wrapper_Operation as a deliberate invalid-argument case, THE test SHALL read the Result_Code and SHALL record the case as a failure if the Result_Code is not -1.

### Requirement 10: Platform test driver

**User Story:** As the developer, I want a COBOL test driver for the Platform_Wrapper that covers the mapping, clock, output and terminal operations, so that the milestone gate proves each one.

#### Acceptance Criteria

1. THE Platform_Test SHALL map an existing file with the Map_File_Operation, read a known byte at a known offset through the returned POINTER, compare it with the expected value, and then release the mapping with the Unmap_File_Operation.
2. THE Platform_Test SHALL create a sparse file of exactly 4,294,967,297 bytes (one byte beyond the 32-bit size limit of 4,294,967,295) in a temporary directory, map it with the Map_File_Operation, read the final byte at offset 4,294,967,296 through the returned POINTER and confirm it matches the expected value without the process faulting (no memory-access fault and execution continues), confirm the reported length equals 4,294,967,297, release the mapping with the Unmap_File_Operation, and delete the file when the test finishes whether it passed or failed so that no multi-GiB file is left behind.
3. IF the Map_File_Operation is called with a path that names no existing file, THEN the Platform_Test SHALL confirm the Result_Code is -1 and confirm no mapping POINTER is dereferenced.
4. THE Platform_Test SHALL call the Clock_Operation twice with no deliberate delay between the two calls and confirm the second value is greater than or equal to the first.
5. WHILE the Platform_Test's own standard output is a pipe, THE Platform_Test SHALL call the Is_TTY_Operation and confirm it reports not a terminal.
6. WHILE the Platform_Test's own standard output is a terminal, THE Platform_Test SHALL call the Is_TTY_Operation and confirm it reports a terminal.
7. WHEN every Platform_Test case passes, THE Platform_Test SHALL print `PLATFORM TESTS: all passed` as its final line and exit with status 0, both when standard output is a terminal and when it is a pipe.
8. IF any Platform_Test case fails, THEN THE Platform_Test SHALL print one line per failing case naming the case, the expected value and the actual value, omit the `PLATFORM TESTS: all passed` line, and exit with a non-zero status.

### Requirement 11: Building and running the wrapper tests

**User Story:** As the developer, I want make targets that compile the wrappers and their tests with the project's flags and run them, so that the milestone gate is one command per wrapper.

#### Acceptance Criteria

1. WHEN `make test-blas` runs, THE Build_System SHALL compile the BLAS_Wrapper and the BLAS_Test with `cobc -x -free -fstatic-call` and `-lopenblas` into `build/test-blas`, with no C source file (any input whose name ends in `.c`) among the compiler inputs, then run `build/test-blas` and exit with the same exit status that `build/test-blas` returned.
2. WHEN `make test-platform` runs, THE Build_System SHALL compile the Platform_Wrapper and the Platform_Test with `cobc -x -free -fstatic-call` and `-lopenblas` into `build/test-platform`, with no C source file (any input whose name ends in `.c`) among the compiler inputs, then run `build/test-platform` and exit with the same exit status that `build/test-platform` returned.
3. IF compiling or linking a wrapper or its test fails, THEN THE Build_System SHALL print the cobc diagnostics, SHALL NOT run the affected test binary, SHALL leave no stale or partially linked `build/test-blas` or `build/test-platform` that a later run could execute, and SHALL exit with a non-zero status.
4. WHEN a wrapper source file and its test source file are both unchanged since the last build, THE Build_System SHALL rebuild neither `build/test-blas` nor `build/test-platform` and SHALL recompile only a wrapper whose own source file changed.
5. WHEN `make test-m2` runs, THE Build_System SHALL run every test in the M2_Test_Suite, and SHALL exit with status 0 if and only if every test exited with status 0.
6. IF any test in the M2_Test_Suite exits with a non-zero status during `make test-m2`, THEN THE Build_System SHALL exit with a non-zero status and SHALL identify which test or tests failed.
7. THE Build_System SHALL keep the existing `make test` target, with a `test-m1` target that runs the existing M1 test suite unchanged and a `test` target that runs both `test-m1` and `test-m2` and exits with status 0 only if both exited 0, so that the M1 suite is preserved and the final milestone gate checks M1 as well as M2.

### Requirement 12: C-free and stray-call audit

**User Story:** As the developer, I want an audit that fails on any C source and on any library call outside the two wrappers, so that the rule "no C anywhere, and the wrappers are the only bridge" is enforced and not just documented.

#### Acceptance Criteria

1. WHEN the FFI_Audit runs, THE FFI_Audit SHALL enumerate the repository's git-tracked files and identify every file whose name ends in `.c` or `.h`, matching the extension case-insensitively.
2. IF the FFI_Audit finds one or more files whose name ends in `.c` or `.h`, THEN THE FFI_Audit SHALL print each such file path on its own line, omit the `FFI-AUDIT TESTS: all passed` line, and exit with a non-zero status.
3. WHEN the FFI_Audit runs, THE FFI_Audit SHALL scan every git-tracked COBOL source file other than the BLAS_Wrapper and the Platform_Wrapper for CALL statements, and SHALL classify a CALL to a Library_Symbol as any CALL whose target is a quoted literal that contains at least one letter and no uppercase letter.
4. IF the FFI_Audit finds a CALL to a Library_Symbol in any COBOL file other than the two Wrappers, THEN THE FFI_Audit SHALL print the file path, the 1-based line number and the called name for each occurrence, omit the `FFI-AUDIT TESTS: all passed` line, and exit with a non-zero status.
5. WHEN the FFI_Audit runs, THE FFI_Audit SHALL scan the BLAS_Wrapper and the Platform_Wrapper for every CALL to a Library_Symbol and SHALL fail if any such CALL targets a lowercase literal that is not in that Wrapper's Wrapper_Allowlist, printing the file path, the 1-based line number and the called name for each such occurrence, omitting the `FFI-AUDIT TESTS: all passed` line, and exiting with a non-zero status.
6. WHEN the FFI_Audit runs, THE FFI_Audit SHALL scan every git-tracked COBOL source file, including the two Wrappers, for any Dynamic_Call and SHALL fail if a Dynamic_Call appears in any COBOL file other than the two Wrappers, printing the file path and the 1-based line number for each such occurrence, omitting the `FFI-AUDIT TESTS: all passed` line, and exiting with a non-zero status.
7. THE FFI_Audit SHALL treat the COBOL `SYSTEM` built-in and CALLs whose target literal contains at least one uppercase letter (a COBOL program-id) as permitted, so that a CALL to `SYSTEM` or to an upper-case COBOL program-id does not cause a failure.
8. IF the FFI_Audit cannot enumerate the repository's git-tracked files, THEN THE FFI_Audit SHALL print an error message indicating that the tracked-file list could not be obtained, omit the `FFI-AUDIT TESTS: all passed` line, and exit with a non-zero status.
9. WHEN the FFI_Audit finds no C source file, no stray Library_Symbol call, no Wrapper_Allowlist violation, and no Dynamic_Call outside the two Wrappers, THE FFI_Audit SHALL print `FFI-AUDIT TESTS: all passed` as its final line and exit with status 0.
