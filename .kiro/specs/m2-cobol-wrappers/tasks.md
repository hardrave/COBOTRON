# Implementation Plan: M2 COBOL wrappers for OpenBLAS and glibc

## Overview

The plan follows the pipeline order of the design, earliest stage first so later stages inherit working code: Makefile wiring, the BLAS_Wrapper, the BLAS gate driver, the Platform_Wrapper, the Platform gate driver, the Makefile-behaviour and FFI audit checks, a checkpoint, then the property layer (thin COBOL harnesses driven by `hypothesis` against numpy and the mapped file), the reference page, and the milestone gate. Languages are those of the design: GnuCOBOL free format for `cobol/` and `tests/cobol/`, Python 3.12 for `tests/python/`, POSIX shell plus bash for `tests/integration/`, and GNU make. No C source is written anywhere; the FFI_Audit enforces that.

Conventions for every task:

- Every leaf task ends with a gate: "Gate: `<command>` → last line `<line>`", run from the repository root, exit status 0. The task is done only after the gate has been run and its last lines and exit code shown to the user. A clean compile is never a gate; the gate runs the actual test.
- Commands run from the repository root. Python gates use `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python …`, which is what the Makefile exports. COBOL tests build to `build/test-<name>` and print `<NAME> TESTS: all passed` on success.
- Per the workflow steering: after a task, run only that task's own test. The full/slow runs (both wrappers together, the 2048×2048 thread-invariance two-run, the >4 GiB sparse map, the full property profile) run only at a checkpoint task and the final gate. A per-task test must stay under a minute; where one would not, it is flagged and a smaller test proposed.
- Property tests have two profiles via `COBOTRON_PBT` (fast ≈ 50 examples, full ≈ 200), from the shared `tests/python/harness.py`. The per-task gate runs `COBOTRON_PBT=fast`; checkpoints and the final gate run `COBOTRON_PBT=full`.
- Make file rules depend only on the `.cob` inputs they build, so make recompiles only a wrapper whose own source changed and rebuilds a test binary only when its wrapper or its test changed.
- The numpy float32 product is the reference. When COBOL output disagrees with numpy, numpy is right until proven otherwise; no fixture, literal, or tolerance is widened to make a test pass.
- Any task that writes COBOL lists, in its result notes, each non-obvious COBOL feature used, one sentence each.

## Tasks

- [x] 1. Makefile wiring and build rules
  - [x] 1.1 Add the M2 variables, file rules and phony targets to the Makefile
    - Reuse `COBC`, `COBFLAGS := -x -free -fstatic-call`; add `BLAS_LIB := -lopenblas`
    - File rule `build/test-blas: cobol/blas.cob tests/cobol/test-blas.cob` compiling `$(COBC) $(COBFLAGS) -o $@ tests/cobol/test-blas.cob cobol/blas.cob $(BLAS_LIB)` to a temp name renamed only on success, so a cobc failure leaves no stale or partial binary; the same shape for `build/test-platform: cobol/platform.cob tests/cobol/test-platform.cob`
    - Phony `test-blas` runs `build/test-blas` with `OPENBLAS_NUM_THREADS=1` then `=4` and exits with the run's status; phony `test-platform` runs `build/test-platform` piped, then under a pseudo-terminal (`script -qec build/test-platform /dev/null`), and exits with the run's status; phony `test-ffi-audit` runs `$(PY) tests/python/test_ffi_audit.py`
    - Do **not** redefine the existing M1 `make test`: keep the current `test` recipe (the M1 suite) unchanged behind a renamed phony `test-m1` target
    - Add a phony `test-m2` target (the M2 aggregate and checkpoint target) that runs the M2_Test_Suite and the M2 property drivers, names any failing suite, and prints `M2 TESTS: all passed` only when every M2 suite exited 0
    - Redefine phony `test` to run `test-m1` then `test-m2`, exiting 0 only if both did, so the final printed line of `make test` is `M2 TESTS: all passed`
    - `## description` help lines (≤ 80 chars) for `test-m1`, `test-m2`, `test-blas`, `test-platform`, `test-ffi-audit`, `test`
    - _Requirements: 11.1, 11.2, 11.3, 11.4, 11.5, 11.6, 11.7_
    - Gate: `make help` → the listing includes `test-m1`, `test-m2`, `test`, `test-blas`, `test-platform` and `test-ffi-audit`; last line is the final `## description` target, exit 0

- [x] 2. BLAS wrapper and gate driver
  - [x] 2.1 Write `cobol/blas.cob` and `cobol/copy/blas.cpy`
    - Program-id `BLAS`, data prefix `BL-`; one unused primary entry and three secondary `ENTRY` points `BL-GEMV`, `BL-GEMM`, `BL-THREAD-COUNT`
    - `BL-GEMV`: validate `n`,`k` in 1…128256 and the three pointers non-null (else −1, `y` untouched, no CALL); lay a `COMP-1 OCCURS` linkage record over the `W` pointer; `CALL "sgemv_"` with `'T'`, Fortran `M=k`, `N=n`, `lda=k`, alpha 1.0, beta 0.0, inc 1, every argument BY REFERENCE, `RETURNING OMITTED`; set RETURN-CODE 0
    - `BL-GEMM`: validate `m`,`k`,`n` in 1…128256 and pointers non-null (else −1, `C` untouched, no CALL); `CALL "sgemm_"` as `'N','N'` with `M=n`,`N=m`,`K=k`, `B` first with `ldb=n`, `A` second with `lda=k`, `C` with `ldc=n`, BY REFERENCE, `RETURNING OMITTED`; set RETURN-CODE 0
    - `BL-THREAD-COUNT`: `CALL "openblas_get_num_threads" RETURNING BL-THREADS`; write the caller's item and RETURN-CODE 0 only after the ≥1 check, else −1 with the caller's item untouched
    - `cobol/copy/blas.cpy`: the caller record descriptions (`BL-` items), no CALL statements
    - _Requirements: 1.1, 1.2, 1.6, 2.1, 2.2, 2.5, 8.1, 8.4, 8.5, 9.1, 9.2, 9.3_
    - COBOL notes to record: `ENTRY "name" USING …` declares an extra linkable symbol in the same program (only with `-fstatic-call`); `SET ADDRESS OF <linkage item> TO <pointer>` lays a COBOL record over a C address; Fortran BLAS needs every argument BY REFERENCE because cobc has no prototype; `RETURNING OMITTED` throws away the `void` return so it never lands in RETURN-CODE; `BL-ALPHA`/`BL-BETA` are `COMP-1` set by `MOVE` not `VALUE`; `BL-TRANS-T PIC X VALUE "T"` is the Fortran transpose flag; the `BL-` prefix keeps data names clear of reserved words (`SIZE`, `OFF`, `VALUE`, `ADDRESS`)
    - Gate (shared with 2.2)

  - [x] 2.2 Write `tests/cobol/test-blas.cob` with the hand-literal and thread cases
    - GEMV exact case (`n ≠ k`, both ≥ 2, dyadic values exact in float32, expected `y` as literals moved at run time, fail on any element off by > 1e-5 absolute)
    - GEMV transpose-sensitive case built so reading `W` as its transpose moves some `y[i]` by ≥ 1.0 (R3.1, R3.2); GEMM shape-sensitive case with `m`,`k`,`n` pairwise different ≥ 2 and expected `C` literals, built so transposing `A` or `B` moves some `C[i,j]` by ≥ 1.0 (R3.3)
    - Invalid-argument cases for `BL-GEMV`/`BL-GEMM` (out-of-range size, null pointer) with a pre-filled sentinel output buffer; confirm RETURN-CODE −1 and every output byte unchanged (R3.4, R9.6)
    - Thread-count case: `ACCEPT … FROM ENVIRONMENT "OPENBLAS_NUM_THREADS"`, call `BL-THREAD-COUNT`, confirm the reported count equals it (R3.5)
    - Thread-invariance case on a real `2048 × 2048` matrix (R1.5, R3.6): the `OPENBLAS_NUM_THREADS=1` run writes its `y` bytes to a temp file, the `=4` run reads them and fails naming both results if any byte differs; the tolerance is never widened. (This case is why the `test-blas` target runs the binary twice; a tiny matrix would not exercise threading. One `2048×2048` GEMV is sub-second, so the per-task gate stays well under a minute.)
    - On success print `BLAS TESTS: all passed` and `MOVE 0 TO RETURN-CODE` before `STOP RUN`; on any failure print one `MISMATCH …` line per case, omit the success line, and stop with non-zero RETURN-CODE
    - _Requirements: 1.3, 1.5, 2.3, 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 3.7, 3.8, 8.2, 8.3, 9.4, 9.5, 9.6_
    - COBOL notes to record: `MOVE` of float literals into `COMP-1` at run time (avoids a `COMP-1 VALUE` clause); `ACCEPT … FROM ENVIRONMENT` reads an environment variable; the thread-invariance case uses a flat byte file written by one run and read by the next to compare across process runs; `MOVE 0 TO RETURN-CODE` before `STOP RUN` keeps a passing run's exit status 0
    - Gate: `make test-blas` → last line `BLAS TESTS: all passed`, exit 0

- [x] 3. Platform wrapper
  - [x] 3.1 Write the file-mapping half of `cobol/platform.cob` and `cobol/copy/platform.cpy`
    - Program-id `PLATFORM`, data prefix `PF-`, **not** `INITIAL`; `WORKING-STORAGE` Mapping_Table (`PF-MAP-COUNT`, `PF-MAP-ENTRY OCCURS 16` of pointer+len)
    - `PF-MAP-FILE`: reject null path; `open` read-only; `fstat` into the 144-byte `struct stat` overlay, reject non-regular (`st_mode` masked by `S_IFMT` ≠ `S_IFREG`) and `st_size` = 0; `mmap` with the length and offset BY VALUE SIZE 8; detect `MAP_FAILED` (all bits set) distinct from NULL; `close` the fd immediately after a successful mmap; record `(ptr, len)`; set the caller's pointer, length and RETURN-CODE 0. Every error path closes any opened fd, leaves the caller's pointer and length untouched, and returns −1
    - `PF-UNMAP-FILE`: match `(ptr, len)` in the table (else −1, release nothing); `munmap` with the length BY VALUE SIZE 8; remove the entry by swapping the last down; RETURN-CODE 0
    - `cobol/copy/platform.cpy`: the caller record descriptions (`PF-` items), no CALL statements
    - _Requirements: 4.1, 4.2, 4.3, 4.4, 4.5, 4.6, 4.7, 4.8, 4.9, 9.1, 9.2, 9.3_
    - COBOL notes to record: a program not declared `INITIAL` keeps its `WORKING-STORAGE` between calls, which is how the Mapping_Table survives from map to unmap; the `struct stat` overlay is a COBOL group with `FILLER` at the glibc offsets (`st_mode` BINARY-LONG at 24, `st_size` BINARY-DOUBLE at 48, 144 bytes total); every `size_t`/`off_t` argument carries `BY VALUE SIZE 8` or cobc cuts it to 32 bits; a `USAGE POINTER` passed BY VALUE is already 64-bit; `MAP_FAILED` is detected by `SET PF-FAILED TO NULL` then `SET PF-FAILED DOWN BY 1` and comparing; every CALL ends with `RETURNING` so no C return leaks into RETURN-CODE
    - Gate (shared with 4.1)

  - [x] 3.2 Write the clock, output and terminal half of `cobol/platform.cob`
    - `PF-CLOCK`: `clock_gettime(CLOCK_MONOTONIC)` into a 16-byte `struct timespec` overlay (two BINARY-DOUBLE); compute `tv_sec + tv_nsec / 1000000000` into a `COMP-2`; −1 with the item untouched on a non-zero return
    - `PF-FLUSH`: `fflush` USING BY VALUE 0; 0 on success, −1 on a non-zero return
    - `PF-IS-TTY`: `isatty(1)`; caller's item 1 for a terminal, 0 otherwise, RETURN-CODE 0 in both cases
    - `PF-TERM-SIZE`: test `isatty(1)` first (−1 if not a terminal); `ioctl(1, TIOCGWINSZ, …)` with the request BY VALUE SIZE 8 into the 8-byte `struct winsize` (four BINARY-SHORT UNSIGNED); −1 with outputs untouched on a non-zero return or a 0 row/col, else copy `ws_row`/`ws_col` and RETURN-CODE 0
    - `PF-RAW-MODE` `CALL "SYSTEM" … "stty raw -echo"`, `PF-COOKED-MODE` `CALL "SYSTEM" … "stty sane"`, reading the exit status; a non-zero status gives −1 with the mode unchanged; `PF-DISCARD-INPUT`: `tcflush(0, TCIFLUSH)`, −1 on a non-zero return
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 6.1, 6.2, 6.3, 6.4, 6.5, 7.1, 7.2, 7.3, 7.4, 7.5, 7.6, 7.7, 7.8, 9.1, 9.2, 9.3_
    - COBOL notes to record: `COMP-2` holds the seconds as a C `double` and the division is COBOL arithmetic, so no float-returning C function is called; `fflush` USING `BY VALUE 0` flushes every stream and avoids the gcc pointer-type warning; `BINARY-SHORT UNSIGNED` is a native-endian 2-byte unsigned integer (C `unsigned short`); the `ioctl` request is an `unsigned long`, so `TIOCGWINSZ` (0x5413) is passed `BY VALUE SIZE 8`; `CALL "SYSTEM"` is a COBOL built-in (uppercase literal), not a C symbol, so the audit permits it and it returns the command's exit status
    - Gate (shared with 4.1)

- [x] 4. Platform gate driver
  - [x] 4.1 Write `tests/cobol/test-platform.cob` with the mapping, clock, output and error cases
    - Map a small committed file with `PF-MAP-FILE`, read a known byte at a known offset through the returned pointer laid over a linkage `PIC X`, compare, then `PF-UNMAP-FILE` (R10.1); a second unmap of the same pointer/length must return −1 (R4.9)
    - Missing-file, zero-byte (empty temp file) and directory error cases each confirm RETURN-CODE −1 with the pointer never dereferenced and outputs untouched (R10.3, R4.5, R4.7)
    - Clock monotonicity: two `PF-CLOCK` calls with no deliberate delay, confirm the second ≥ the first (R10.4)
    - `PF-IS-TTY` on the piped run reports 0 (R10.5); `PF-FLUSH` after a no-newline `DISPLAY` so the text reaches the pipe before later output (R6.1, R6.3)
    - Same pass/fail discipline: `PLATFORM TESTS: all passed` and `MOVE 0 TO RETURN-CODE` only when all cases pass, else one line per failing case and a non-zero stop
    - _Requirements: 4.1, 4.5, 4.7, 4.8, 4.9, 5.2, 6.1, 6.3, 6.5, 9.4, 9.5, 9.6, 10.1, 10.3, 10.4, 10.5, 10.7, 10.8_
    - COBOL notes to record: `SET ADDRESS OF <linkage PIC X> TO PF-MAP-PTR` then `SET PF-MAP-PTR UP BY n` reads mapped bytes at an offset; `CALL "SYSTEM"` makes the empty temp file and removes it; a non-zero RETURN-CODE from a non-invalid case is recorded as a failure of the operation under test
    - Gate: `make test-platform` → last line `PLATFORM TESTS: all passed`, exit 0

  - [x] 4.2 Add the >4 GiB sparse-map and pseudo-terminal cases to `tests/cobol/test-platform.cob`
    - Create a sparse file of exactly 4,294,967,297 bytes in a temp directory (`SYSTEM "truncate -s 4294967297 …"`), write a known sentinel at offset 4,294,967,296, map it, read that last byte through the pointer without faulting, confirm `PF-MAP-LEN` = 4,294,967,297, unmap, and delete the file in a cleanup path that runs whether the test passed or failed (R4.2, R4.3, R10.2). The file is sparse, so it costs only a few blocks on disk, not 4 GiB, and the one page fault on the last byte keeps the case sub-second; the temp dir and file are removed on pass or fail so nothing multi-GiB is left behind
    - Under the pseudo-terminal invocation only (a controlling terminal exists): `PF-IS-TTY` reports non-zero (R10.6), `PF-TERM-SIZE` returns positive rows/cols, `PF-RAW-MODE`/`PF-COOKED-MODE` round-trip, `PF-DISCARD-INPUT` succeeds; on the piped run these are the defined not-a-terminal outcomes (−1 for size, skipped for mode), not failures
    - The success line is confirmed on both the pipe (primary run) and the terminal (pty run), per the `test-platform` target's two invocations
    - _Requirements: 4.2, 4.3, 6.6, 7.1, 7.4, 7.5, 7.6, 10.2, 10.6, 10.7_
    - COBOL notes to record: `CALL "SYSTEM"` with `truncate` builds the sparse file and a `finally`-style cleanup paragraph runs on both the pass and fail exits so the multi-GiB sparse file is always deleted
    - Gate: `make test-platform` → last line `PLATFORM TESTS: all passed`, exit 0

- [x] 5. Makefile behaviour and FFI audit
  - [x] 5.1 Write `tests/integration/make-wrappers.sh`
    - Unchanged sources rebuild neither binary and a touch of one wrapper recompiles only that wrapper (R11.4); a cobc error (a copy of a wrapper with a syntax error) leaves no runnable `build/test-blas`/`build/test-platform` and exits non-zero (R11.3); `make test-m2` exits 0 iff every M2 suite did and names any failing suite (R11.5, R11.6)
    - Assert that `make test` depends on and runs both `test-m1` and `test-m2` (R11.7) by checking that `make -n test` invokes both targets, without running the slow M1 suite
    - Assert exit status, the set of recompiled objects, the absence of a stale binary, and the named failing suite, all against copies in a temp build dir so the real binaries are untouched
    - _Requirements: 11.3, 11.4, 11.5, 11.6, 11.7_
    - Gate: `tests/integration/make-wrappers.sh` → last line `MAKE-WRAPPERS TESTS: all passed`, exit 0

  - [x] 5.2 Write `tests/python/test_ffi_audit.py` (the FFI_Audit) and its planted cases
    - Stdlib only: `git ls-files`; flag any `.c`/`.h` (case-insensitive); tokenize each COBOL file into `CALL`-verb statements (joining across source lines) and classify the target: lowercase-with-at-least-one-letter literal = Library_Symbol, uppercase literal = program-id, bare identifier = Dynamic_Call
    - Fail on any stray Library_Symbol call outside the two wrappers, any wrapper call outside its allowlist (BLAS `{sgemv_, sgemm_, openblas_get_num_threads}`, Platform `{open, close, fstat, mmap, munmap, clock_gettime, fflush, isatty, ioctl, tcflush}`), any Dynamic_Call outside the wrappers, or a `git ls-files` failure; permit `SYSTEM`
    - Planted cases run on temp repos: a `.h` entry, a stray lowercase call in a non-wrapper file, a non-allowlisted call in a synthetic wrapper, a Dynamic_Call outside the wrappers, a simulated `git ls-files` failure; plus the clean real-repo run
    - On success print `FFI-AUDIT TESTS: all passed` and exit 0; on any finding print the path (and line and name where applicable), omit the success line, exit non-zero
    - _Requirements: 12.1, 12.2, 12.3, 12.4, 12.5, 12.6, 12.7, 12.8, 12.9_
    - Gate: `make test-ffi-audit` → last line `FFI-AUDIT TESTS: all passed`, exit 0

- [x] 6. Checkpoint: wrappers, gate drivers and audit
  - Run the gates of 2.2, 4.1, 4.2, 5.1 and 5.2 again at full size (both wrappers, the `2048 × 2048` thread-invariance two-run under `OPENBLAS_NUM_THREADS=1` then `=4`, the >4 GiB sparse map, the pseudo-terminal run) and show their last lines and exit codes.
  - Ensure all tests pass, ask the user if questions arise.

- [x] 7. Property layer: harnesses and the BLAS products
  - [x] 7.1 Write the thin COBOL harnesses and their make rules
    - `tests/cobol/blas-harness.cob` → `build/blas-harness` and `tests/cobol/platform-harness.cob` → `build/platform-harness`, each reading one generated case from a binary input file and writing its outputs to a binary output file, CALLing only the wrapper entries (never a library symbol), so the FFI_Audit still passes with them present
    - File rules `build/blas-harness: cobol/blas.cob tests/cobol/blas-harness.cob` and `build/platform-harness: cobol/platform.cob tests/cobol/platform-harness.cob` with real dependencies; extend `tests/python/harness.py` with the `COBOTRON_PBT` fast/full profile switch
    - _Requirements: 1.1, 2.1, 4.1, 5.1, 9.1_
    - COBOL notes to record: the harness does binary record I/O (fixed-length `RECORDING MODE F` or `BY` buffers) to exchange raw float/pointer bytes with the Python driver; it CALLs only the uppercase wrapper entry names, so the FFI_Audit classifies every target as a permitted program-id
    - Gate (shared with 7.2)

  - [x] 7.2 Write the GEMV numpy-reference property test in `tests/python/test_blas_gemv.py`
    - Generate small `n`,`k` (≈ 1…64) and finite float32 `W`,`x` in [-1,1], run `build/blas-harness`, compare with numpy `W @ x` under `allclose(y, ref, rtol=1e-4, atol=k*1e-6)`, confirm RETURN-CODE 0
    - **Property 1: GEMV matches the numpy float32 reference**
    - **Validates: Requirements 1.1, 1.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_blas_gemv.py` → last line `BLAS-GEMV TESTS: all passed`

  - [x] 7.3 Add the GEMV bit-exact property test to `tests/python/test_blas_gemv.py`
    - Inputs whose every product and partial sum is exactly representable in float32 (small dyadic rationals); each `y[i]` bit-identical to the exact reference
    - **Property 2: GEMV is bit-exact on exactly-representable inputs**
    - **Validates: Requirements 1.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_blas_gemv.py` → last line `BLAS-GEMV TESTS: all passed`

  - [x] 7.4 Add the GEMV transpose metamorphic property test to `tests/python/test_blas_gemv.py`
    - Small `n,k ≥ 2` with `Wᵀ ≠ W`: the output matches numpy `W @ x` under the `k`-scaled tolerance while failing the same comparison against `Wᵀ @ x`, proving the transpose flag and `lda=k`
    - **Property 3: GEMV uses `W`, not its transpose**
    - **Validates: Requirements 1.2, 3.1, 3.2**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_blas_gemv.py` → last line `BLAS-GEMV TESTS: all passed`

  - [x] 7.5 Write the GEMM numpy-reference property test in `tests/python/test_blas_gemm.py`
    - Generate small `m`,`k`,`n` (≈ 1…64) and finite float32 `A`,`B` in [-1,1], run `build/blas-harness`, compare with numpy `A @ B` under `allclose(C, ref, rtol=1e-4, atol=k*1e-6)`, confirm RETURN-CODE 0
    - **Property 4: GEMM matches the numpy float32 reference**
    - **Validates: Requirements 2.1, 2.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_blas_gemm.py` → last line `BLAS-GEMM TESTS: all passed`

  - [x] 7.6 Add the GEMM bit-exact property test to `tests/python/test_blas_gemm.py`
    - Inputs whose every product and partial sum is exactly representable in float32; each `C[i,j]` bit-identical to the exact reference
    - **Property 5: GEMM is bit-exact on exactly-representable inputs**
    - **Validates: Requirements 2.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_blas_gemm.py` → last line `BLAS-GEMM TESTS: all passed`

  - [x] 7.7 Add the GEMM transpose metamorphic property test to `tests/python/test_blas_gemm.py`
    - Small `m`,`k`,`n` pairwise different ≥ 2: the output matches numpy `A @ B` under the `k`-scaled tolerance while failing it against the products from transposing `A` or `B`
    - **Property 6: GEMM computes `A B`, not a transposed variant**
    - **Validates: Requirements 2.2, 3.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_blas_gemm.py` → last line `BLAS-GEMM TESTS: all passed`

  - [x] 7.8 Write the thread-independence property test in `tests/python/test_blas_threads.py`
    - Run the harness on the same input under `OPENBLAS_NUM_THREADS=1` and `=4`; the output bytes are byte-for-byte identical and the Result_Code is the same. Generated cases stay small for speed; the full-size `2048 × 2048` bar lives in the `test-blas` gate driver (task 2.2), so this per-task property run stays fast
    - **Property 7: BLAS products are independent of the thread count**
    - **Validates: Requirements 1.5, 3.6**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_blas_threads.py` → last line `BLAS-THREADS TESTS: all passed`

- [x] 8. Property layer: wrapper contract and platform
  - [x] 8.1 Write the Result_Code-domain property test in `tests/python/test_wrapper_contract.py`
    - Drive every wrapper entry through the harnesses with valid and invalid arguments; the Result_Code left in RETURN-CODE is always exactly 0 or −1 and never any other value
    - **Property 8: Result_Code is always 0 or −1**
    - **Validates: Requirements 9.1**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_wrapper_contract.py` → last line `WRAPPER-CONTRACT TESTS: all passed`

  - [x] 8.2 Add the failed-operation output-preservation property test to `tests/python/test_wrapper_contract.py`
    - Call each operation with invalid arguments (out-of-range sizes, null pointers, missing file, unknown unmap, non-terminal size) over sentinel-filled output buffers; Result_Code −1 and every output byte identical to its value at entry
    - **Property 9: A failed operation leaves its outputs unchanged**
    - **Validates: Requirements 1.6, 2.5, 4.5, 4.9, 7.2, 9.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_wrapper_contract.py` → last line `WRAPPER-CONTRACT TESTS: all passed`

  - [x] 8.3 Write the map/read round-trip property test in `tests/python/test_platform_map.py`
    - Generate readable regular files of 1+ bytes; `PF-MAP-FILE` sets the length to the file's byte length and returns a pointer through which byte `i` equals the file's byte `i` for every `i`; the first `PF-UNMAP-FILE` succeeds and removes the entry, so a second with the same pointer/length fails and releases nothing
    - **Property 10: Map then read reproduces the file; the mapping table round-trips**
    - **Validates: Requirements 4.1, 4.4, 4.8, 4.9**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_platform_map.py` → last line `PLATFORM-MAP TESTS: all passed`

  - [x] 8.4 Write the monotonic-clock property test in `tests/python/test_platform_clock.py`
    - Any two successive successful `PF-CLOCK` calls in one harness run: the later seconds value ≥ the earlier, and the later Result_Code is 0
    - **Property 11: The monotonic clock never runs backward**
    - **Validates: Requirements 5.2, 10.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_platform_clock.py` → last line `PLATFORM-CLOCK TESTS: all passed`

- [x] 9. Property layer: FFI audit classification
  - [x] 9.1 Write the C-source-flagging property test in `tests/python/test_ffi_audit_classify.py`
    - Over generated lists of tracked paths, the FFI_Audit flags a path iff its name ends in `.c` or `.h` compared case-insensitively, and flags no other path
    - **Property 12: The FFI_Audit flags exactly the C-source files**
    - **Validates: Requirements 12.1**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_ffi_audit_classify.py` → last line `FFI-AUDIT-CLASSIFY TESTS: all passed`

  - [x] 9.2 Add the CALL-target classification property test to `tests/python/test_ffi_audit_classify.py`
    - Over generated `CALL` statements, the target is a Library_Symbol iff it is a quoted literal with at least one letter and no uppercase letter; a literal with an uppercase letter (including `SYSTEM`) is never one, and a bare identifier is a Dynamic_Call
    - **Property 13: The FFI_Audit classifies a CALL target correctly**
    - **Validates: Requirements 12.3, 12.7**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_ffi_audit_classify.py` → last line `FFI-AUDIT-CLASSIFY TESTS: all passed`

- [x] 10. Reference documentation
  - [x] 10.1 Write `docs/wrappers.md`
    - The two wrappers, every entry point and its caller-layer parameters, the two calling layers and the spike rules (Fortran BLAS column-major, BY VALUE SIZE 8, RETURNING OMITTED, MAP_FAILED detection, non-`INITIAL` storage for the mapping table), the Result_Code contract, and the C-struct overlays (`stat`, `timespec`, `winsize`) at their glibc offsets; a short note that the FFI_Audit enforces the C-free and single-bridge rule
    - _Requirements: 4.4, 9.1, 9.2, 11.1, 12.9_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -c "import pathlib; t=pathlib.Path('docs/wrappers.md').read_text(); print(all(k in t for k in ['BL-GEMV','PF-MAP-FILE','BY VALUE SIZE 8','MAP_FAILED','RETURNING OMITTED']))"` → last line `True`

- [x] 11. Checkpoint: full property profile
  - Run the gates of 7.2–7.8, 8.1–8.4, 9.1 and 9.2 again with `COBOTRON_PBT=full` (100+ examples each), plus `make test-m2`, and show their last lines and exit codes.
  - Ensure all tests pass, ask the user if questions arise.

- [x] 12. Milestone gate and commit
  - [x] 12.1 Run the M2 milestone gate
    - Run `make test`, which runs `test-m1` (the full existing M1 suite) then `test-m2` (build/test-blas and build/test-platform, the FFI_Audit, and the full property profile), so both the M1 and M2 suites are checked at the gate; confirm `docs/wrappers.md` exists, and show the last lines and exit codes
    - The run exits 0 only if both `test-m1` and `test-m2` did, and its last printed line is `M2 TESTS: all passed`
    - If any stage fails, fix the earliest failing stage first; never widen a tolerance or edit a literal to make a test pass
    - _Requirements: 11.1, 11.2, 11.5, 11.6, 11.7, 12.9_
    - Gate: `make test` → last line `M2 TESTS: all passed`, exit 0

  - [x] 12.2 Commit the milestone
    - `git add` the M2 files by name (`cobol/blas.cob`, `cobol/platform.cob`, `cobol/copy/*.cpy`, `tests/cobol/test-blas.cob`, `tests/cobol/test-platform.cob`, `tests/cobol/*-harness.cob`, `tests/python/test_ffi_audit*.py`, `tests/python/test_blas_*.py`, `tests/python/test_platform_*.py`, `tests/python/test_wrapper_contract.py`, `tests/integration/make-wrappers.sh`, `docs/wrappers.md`, `Makefile`, `tests/python/harness.py`); confirm `git diff --cached --name-only | grep -E '^(models|build|\.venv)/'` prints nothing; commit with `feat(m2): COBOL wrappers for OpenBLAS and glibc with tests and FFI audit`; do not push
    - _Requirements: 11.1_
    - Gate: `git log -1 --format=%s` → last line `feat(m2): COBOL wrappers for OpenBLAS and glibc with tests and FFI audit`

## Notes

- `test-m2` is the M2 aggregate and checkpoint target (the two gate drivers, the FFI_Audit, and the property layer, per the design's Testing Strategy); `test-m1` runs the existing M1 suite unchanged; `make test` runs `test-m1` then `test-m2` and is the final milestone gate, so M1 is re-checked only there, not at the M2 checkpoints.
- No sub-task is marked optional. Every test sub-task is either part of the `test-m2` aggregate or the gate of its own task (`make-wrappers.sh`), so none can be skipped — the same reasoning the M1 plan used.
- Each property sub-task carries a comment tag `# Feature: m2-cobol-wrappers, Property <n>: <title>` in its test function and uses the shared `PBT` settings and the `COBOTRON_PBT` fast/full profile switch from `tests/python/harness.py`.
- The property tests drive the wrappers only through `build/blas-harness`/`build/platform-harness`, which CALL only the wrapper entries, so the FFI_Audit keeps passing with the harnesses present.
- The numpy float32 product is authoritative: a BLAS disagreement means the COBOL is wrong until proven otherwise, and no tolerance, literal, or fixture is loosened to pass. The hand-written exact cases keep their bit-identity / 1e-5 checks; the generated cases use `allclose(rtol=1e-4, atol=k*1e-6)` because numpy and OpenBLAS accumulate in different orders.
- Generated size variables (`n`, `k`, `m`) stay small (≈ 1…64); the large end of the legal domain is covered only by the fixed `2048 × 2048` thread-invariance case and the >4 GiB sparse map, never by the generators.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["2.1"] },
    { "id": 2, "tasks": ["2.2", "3.1"] },
    { "id": 3, "tasks": ["3.2"] },
    { "id": 4, "tasks": ["4.1", "5.2"] },
    { "id": 5, "tasks": ["4.2"] },
    { "id": 6, "tasks": ["5.1"] },
    { "id": 7, "tasks": ["7.1"] },
    { "id": 8, "tasks": ["7.2", "7.5", "7.8", "8.1", "8.3", "8.4", "9.1"] },
    { "id": 9, "tasks": ["7.3", "7.6", "8.2", "9.2"] },
    { "id": 10, "tasks": ["7.4", "7.7"] },
    { "id": 11, "tasks": ["10.1"] },
    { "id": 12, "tasks": ["12.1"] },
    { "id": 13, "tasks": ["12.2"] }
  ]
}
```
