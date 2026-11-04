# Design Document: M2 COBOL wrappers for OpenBLAS and glibc

## Overview

M2 builds the two COBOL programs that are the only places in the project allowed to call a non-COBOL symbol, plus the tests and build rules that prove them:

1. **`cobol/blas.cob`** (program-id `BLAS`, data prefix `BL-`) wraps the OpenBLAS products the model needs (`sgemv_`, `sgemm_`) and reports the OpenBLAS thread count (`openblas_get_num_threads`).
2. **`cobol/platform.cob`** (program-id `PLATFORM`, data prefix `PF-`) wraps the glibc operations the runtime needs: map a file read-only, read the monotonic clock, flush stdout, inspect and control the terminal, discard pending input.
3. **`tests/cobol/test-blas.cob`** → `build/test-blas`, which prints `BLAS TESTS: all passed` on success.
4. **`tests/cobol/test-platform.cob`** → `build/test-platform`, which prints `PLATFORM TESTS: all passed` on success.
5. **`tests/python/test_ffi_audit.py`** → the FFI_Audit, which prints `FFI-AUDIT TESTS: all passed` on success.
6. The Makefile rules `test-blas`, `test-platform`, `test-ffi-audit`, `test-m2` and `test`, with real dependencies so only a changed wrapper or test recompiles. `test-m2` runs the M2 suite and its property drivers and is what checkpoints run; `test` aggregates `test-m1` (the unchanged M1 suite) and `test-m2`, so the final milestone gate still checks M1.

The gate (from `roadmap.md`) is that `build/test-blas` and `build/test-platform` pass. Every later milestone calls these two wrappers instead of a C or Fortran symbol; M2 provides and tests them, and the callers come in M3 (Weight_Loader), M5 (transformer math), M6 (generation) and M8 (TUI).

Main decisions, each explained in its section:

- **One program per wrapper, one secondary `ENTRY` per operation.** A caller selects an operation by calling that entry name (`CALL "BL-GEMV" …`, `CALL "PF-MAP-FILE" …`), not by passing a function-code argument. With `-fstatic-call` each `ENTRY` becomes a linkable symbol the way the program-id does. All of a program's entries share its `WORKING-STORAGE`, which is how the Platform_Wrapper's mapping table survives between a Map_File_Operation and the matching Unmap_File_Operation.
- **Two calling layers, two conventions.** The caller↔wrapper layer is ordinary COBOL: every argument `BY REFERENCE`, the Result_Code returned in `RETURN-CODE`. The wrapper↔C layer follows the spike rules: Fortran BLAS all `BY REFERENCE`; every `size_t`/`off_t`/`long` `BY VALUE SIZE 8`; `RETURNING` or `RETURNING OMITTED` on every CALL. Callers never see the C convention; that is the whole point of the wrappers.
- **BLAS is reached only through the Fortran interface, column-major.** Row-major `y = W x` for an `n × k` matrix `W` is `sgemv_('T', k, n, 1.0, W, k, x, 1, 0.0, y, 1)`. The analogous `sgemm_` setup computes row-major `C = A B` by asking Fortran for `Cᵀ = Bᵀ Aᵀ` with the leading dimensions of the row-major buffers. Getting the transpose flags and leading dimensions right is the one thing the BLAS tests must prove, so every BLAS case is built to fail loudly if a flag is wrong.
- **No BLAS function that returns a float is ever called.** `openblas_get_num_threads` returns an `int`, so it is safe. `sdot_` and friends are banned; dot products come from `sgemv_`/`sgemm_`.
- **The file mapper handles lengths that do not fit in 32 bits.** Every length and offset passed to `mmap`/`munmap` carries `BY VALUE SIZE 8`, and `MAP_FAILED` (all bits set) is detected as distinct from a null pointer. The Weight_File is 4,943,276,800 bytes, over 4 GiB, so a short map would crash on the last byte (the spike proved this).
- **Result_Code is always 0 or −1.** Every operation leaves 0 on success and −1 on invalid arguments or a failed system/library call, and leaves the caller's output parameters untouched on failure. A successful `STOP RUN` in a test driver does `MOVE 0 TO RETURN-CODE` first, so no C return value leaks into the exit status.
- **The C-free rule is enforced, not just documented.** The FFI_Audit walks the git-tracked files and fails on any `.c`/`.h`, on any lowercase-literal library CALL outside the two wrappers, on any allowlist violation inside them, and on any `CALL identifier` (Dynamic_Call) outside them.

### Research findings that shape the design

All of these are settled in `spikes/NOTES.md`; they are summarised here because they are load-bearing for the interfaces below.

- cobc emits `extern int f ();` for every un-prototyped external function and casts each argument itself, so the calling convention is COBOL's responsibility. CBLAS and any float-returning BLAS function are unusable: a `COMP-1` passed `BY VALUE` is promoted to `double`, and a float return lands in the integer register. The Fortran BLAS interface (all arguments are pointers, result written through an output argument) sidesteps both.
- Fortran BLAS is column-major. A row-major `n × k` matrix is bit-for-bit a column-major `k × n` matrix, so the transpose flag and leading dimension are how row-major data is read correctly. OpenBLAS's `sgemv_`/`sgemm_` do not read the hidden Fortran string-length argument, so it is left out.
- `BY VALUE` integers are cut to 32 bits unless a `SIZE 8` phrase is present; the 5 GiB map in the spike crashed on its last byte without it. `POINTER` items `BY VALUE` are already 64-bit.
- `mmap` fails with `MAP_FAILED = (void *) -1`, not NULL. In COBOL: `SET p TO NULL`, `SET p DOWN BY 1`, compare.
- `fstat` is a real exported symbol since glibc 2.33, so no `__fxstat` shim is needed. For x86-64 glibc, `struct stat` is 144 bytes with `st_size` (int64) at offset 48, and `struct timespec` is two int64 values.
- `fflush(NULL)` is the one function cobc sees a real prototype for (the generated C includes `<stdio.h>`); passing `BY VALUE 0` avoids a gcc type warning. Without a flush, DISPLAY output stays in the stdio buffer on a pipe or file and a later raw write overtakes it.
- Terminal raw/cooked modes are set with the `stty` command through the COBOL `SYSTEM` built-in. `SYSTEM` is a COBOL statement, not a C symbol, so it is permitted and the audit does not flag it. The remaining terminal calls (`isatty`, `ioctl` with `TIOCGWINSZ`, `tcflush`) are glibc symbols and live in the Platform_Wrapper. Terminal control was listed "not tested yet" in the spike; M2 is where it is proven, following the same struct-as-group and `SIZE 8` rules.
- `OFF`, `SIZE`, `VALUE`, `ADDRESS` and many others are reserved words; the `BL-`/`PF-` prefixes keep data names clear of them.

## Architecture

```mermaid
flowchart LR
  subgraph callers[Later-milestone callers]
    M3[M3 Weight_Loader]
    M5[M5 transformer math]
    M8[M8 TUI]
  end
  subgraph wrappers[M2 wrappers: the only FFI bridge]
    BL[cobol/blas.cob<br/>BL-GEMV BL-GEMM BL-THREAD-COUNT]
    PF[cobol/platform.cob<br/>PF-MAP-FILE PF-UNMAP-FILE PF-CLOCK<br/>PF-FLUSH PF-IS-TTY PF-TERM-SIZE<br/>PF-RAW-MODE PF-COOKED-MODE PF-DISCARD-INPUT]
  end
  subgraph libs[External libraries]
    OB[[OpenBLAS<br/>sgemv_ sgemm_ openblas_get_num_threads]]
    GL[[glibc<br/>open fstat mmap munmap close<br/>clock_gettime fflush isatty ioctl tcflush]]
    SH[[SYSTEM: stty]]
  end
  M3 --> PF
  M5 --> BL
  M8 --> PF
  BL -->|BY REFERENCE, RETURNING| OB
  PF -->|SIZE 8 / BY REFERENCE, RETURNING| GL
  PF -->|SYSTEM built-in| SH
  subgraph tests[M2 tests]
    TB[tests/cobol/test-blas.cob<br/>build/test-blas]
    TP[tests/cobol/test-platform.cob<br/>build/test-platform]
    FA[tests/python/test_ffi_audit.py]
  end
  TB --> BL
  TP --> PF
  FA -.scans.-> BL
  FA -.scans.-> PF
```

### Files added in M2

```text
cobol/blas.cob               BLAS_Wrapper  (program-id BLAS, prefix BL-)
cobol/platform.cob           Platform_Wrapper (program-id PLATFORM, prefix PF-)
cobol/copy/blas.cpy          shared record layouts for callers of BLAS (prefix BL-)
cobol/copy/platform.cpy      shared record layouts for callers of PLATFORM (prefix PF-)
tests/cobol/test-blas.cob    BLAS_Test   -> build/test-blas
tests/cobol/test-platform.cob Platform_Test -> build/test-platform
tests/python/test_ffi_audit.py  FFI_Audit
docs/wrappers.md             this design, as the M2 reference page (written in the doc task)
```

No file under `cobol/` other than `blas.cob` and `platform.cob` may CALL a library symbol, and no COBOL file outside the two wrappers may use a Dynamic_Call; the FFI_Audit enforces both (Requirement 12). The copybooks hold only COBOL record descriptions, no CALL statements, so they are not a bridge.

### Build and process conventions

- Compile flags are the project's: `COBFLAGS := -x -free -fstatic-call`, link with `-lopenblas`. `-x` builds an executable; `-free` is free-format source; `-fstatic-call` makes cobc emit normal C calls the linker resolves against `-lopenblas` and libc, instead of libcob searching for a COBOL module at run time (Requirement 11 criteria 1–2).
- Each test binary prints its final success line (`BLAS TESTS: all passed`, `PLATFORM TESTS: all passed`, `FFI-AUDIT TESTS: all passed`) only when every case passed, and exits 0; on any failure it prints one line per failing case and exits non-zero, omitting the success line (Requirements 3, 10, 12).
- Every wrapper operation returns 0 or −1 in `RETURN-CODE`; the test drivers read it and `MOVE 0 TO RETURN-CODE` before a successful `STOP RUN` (Requirement 9).
- The wrappers are **not** declared `INITIAL`, so GnuCOBOL keeps their `WORKING-STORAGE` between calls. That persistence is what lets the mapping table accumulate entries across calls (Requirement 4 criterion 4). This is a non-obvious COBOL point: an `INITIAL` program would reset its storage on every entry and lose the table.

## Components and Interfaces

Two calling layers appear throughout. The **caller layer** is COBOL-to-COBOL: a later program `CALL`s an entry name with all arguments `BY REFERENCE` (the COBOL default) and reads the Result_Code from `RETURN-CODE`. The **FFI layer** is the wrapper calling C or Fortran, following the spike rules. The tables below give the caller layer (what M3/M5/M8 see) and then the FFI layer (how the wrapper satisfies it).

COBOL type legend, from `tech.md` and reused from `docs/weight-format.md`:

| COBOL USAGE | C type | Bytes |
| --- | --- | --- |
| `BINARY-LONG` | `int` | 4, native-endian |
| `BINARY-DOUBLE` | `int64_t` | 8, native-endian |
| `BINARY-DOUBLE UNSIGNED` | `uint64_t` / `size_t` | 8, native-endian |
| `COMP-1` | `float` | 4 |
| `COMP-2` | `double` | 8 |
| `USAGE POINTER` | `void *` | 8 |

A plain `PIC 9(n) COMP`/`BINARY` field is big-endian in GnuCOBOL and is never passed to C.

### BLAS_Wrapper (`cobol/blas.cob`, program-id `BLAS`, prefix `BL-`)

The program has one primary entry (unused by callers) and three secondary `ENTRY` points. `ENTRY "name" USING …` declares an extra callable symbol in the same program; its `USING` items become `LINKAGE SECTION` records that the caller's `BY REFERENCE` arguments are laid over.

#### `BL-GEMV` — GEMV_Operation (Requirement 1)

Caller layer, all `BY REFERENCE`:

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `BL-W-PTR` | `USAGE POINTER` | in | start of row-major float32 `W`, `n` rows × `k` cols |
| 2 | `BL-X` | group of `COMP-1 OCCURS k` (`USAGE POINTER` accepted) | in | vector `x`, length `k` |
| 3 | `BL-Y` | group of `COMP-1 OCCURS n` | out | vector `y`, length `n` |
| 4 | `BL-N` | `BINARY-LONG` | in | rows `n`, 1…128256 |
| 5 | `BL-K` | `BINARY-LONG` | in | cols `k`, 1…128256 |

`W` is passed as a `POINTER` because in the real runtime it is an address inside the mapped Weight_File, not a COBOL array; `x` and `y` are passed as pointers or groups. The wrapper lays a `LINKAGE SECTION` `COMP-1 OCCURS` record over `W` via `SET ADDRESS OF BL-W-MAT TO BL-W-PTR` so OpenBLAS receives the matrix address.

Validation before any CALL (criterion 6): `BL-N` and `BL-K` in 1…128256, and none of the three pointers null. On any failure, set `RETURN-CODE` to −1, do not touch `BL-Y`, make no CALL to `sgemv_`, and return.

FFI layer (criterion 2): the row-major `n × k` matrix is a column-major `k × n` matrix, so

```cobol
CALL "sgemv_" USING BY REFERENCE BL-TRANS-T   *> "T"
                    BL-K BL-N                 *> Fortran M=k, N=n
                    BL-ALPHA                  *> COMP-1 1.0
                    BL-W-MAT BL-K             *> A and lda=k
                    BL-X BL-INC1              *> incx=1
                    BL-BETA                   *> COMP-1 0.0
                    BL-Y BL-INC1              *> incy=1
              RETURNING OMITTED
```

Every argument `BY REFERENCE`; `BL-ALPHA`=1.0 and `BL-BETA`=0.0 are `COMP-1`; `BL-INC1`=1, `BL-TRANS-T`=`"T"`. `RETURNING OMITTED` throws away the `void` return so it never lands in `RETURN-CODE`. On return set `RETURN-CODE` to 0.

#### `BL-GEMM` — GEMM_Operation (Requirement 2)

Caller layer, all `BY REFERENCE`:

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `BL-A-PTR` | `USAGE POINTER` | in | row-major `A`, `m × k` |
| 2 | `BL-B-PTR` | `USAGE POINTER` | in | row-major `B`, `k × n` |
| 3 | `BL-C-PTR` | `USAGE POINTER` | out | row-major `C`, `m × n` |
| 4 | `BL-M` | `BINARY-LONG` | in | rows of `A`/`C`, 1…128256 |
| 5 | `BL-K` | `BINARY-LONG` | in | cols of `A` / rows of `B`, 1…128256 |
| 6 | `BL-N` | `BINARY-LONG` | in | cols of `B`/`C`, 1…128256 |

Validation (criterion 5): all of `m`, `k`, `n` in 1…128256, pointers non-null; else −1, `C` untouched, no CALL.

FFI layer (criterion 2): row-major `C = A B` is the same memory as column-major `Cᵀ = Bᵀ Aᵀ`. In Fortran terms, asking for `C` (as column-major `n × m`) with `transa='N'`, `transb='N'`, dimensions `(n, m, k)`, and leading dimensions equal to the row strides of the row-major buffers (`ldb = n`, `lda = k`, `ldc = n`) produces the row-major product with no extra transpose of the data:

```cobol
CALL "sgemm_" USING BY REFERENCE BL-TRANS-N BL-TRANS-N  *> "N","N"
                    BL-N BL-M BL-K                      *> Fortran M=n, N=m, K=k
                    BL-ALPHA
                    BL-B-MAT BL-N                        *> B first, ldb=n
                    BL-A-MAT BL-K                        *> A second, lda=k
                    BL-BETA
                    BL-C-MAT BL-N                        *> C, ldc=n
              RETURNING OMITTED
```

The swap of `A` and `B` and of the `M`/`N` dimensions is the standard row-major-via-column-major trick; it is verified by the pairwise-different shape case in Requirement 3 criterion 3, which fails if any flag or dimension is wrong. Set `RETURN-CODE` to 0 on return.

#### `BL-THREAD-COUNT` — Thread_Count_Operation (Requirement 8)

Caller layer: one param `BL-THREADS` (`BINARY-LONG`, out). FFI layer: `openblas_get_num_threads` returns a C `int`, which is safe to read (criterion 4 forbids only float-returning functions):

```cobol
CALL "openblas_get_num_threads" RETURNING BL-THREADS
```

If `BL-THREADS` < 1, set `RETURN-CODE` to −1 and leave the caller's item unchanged (criterion 5); otherwise set it to the returned count and `RETURN-CODE` to 0. The caller's item is only written on success, so "leave unchanged" means the wrapper copies into the caller's item only after the ≥1 check passes.

### Platform_Wrapper (`cobol/platform.cob`, program-id `PLATFORM`, prefix `PF-`)

One primary entry plus nine secondary `ENTRY` points. `WORKING-STORAGE` holds the Mapping_Table (see Data Models) and is retained between calls because the program is not `INITIAL`.

#### `PF-MAP-FILE` — Map_File_Operation (Requirement 4)

Caller layer, all `BY REFERENCE`:

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `PF-PATH-PTR` | `USAGE POINTER` | in | address of a NUL-terminated path, or a `PIC X` Z-literal |
| 2 | `PF-MAP-PTR` | `USAGE POINTER` | out | start of the mapping |
| 3 | `PF-MAP-LEN` | `BINARY-DOUBLE UNSIGNED` | out | mapped byte length |

FFI layer, in order. All integer widths that are `size_t`/`off_t`/`int` are noted:

1. Reject a null `PF-PATH-PTR` (criterion 5) → −1, outputs untouched.
2. `CALL "open" USING BY REFERENCE PF-PATH BY VALUE PF-O-RDONLY BY VALUE 0 RETURNING PF-FD` where `PF-O-RDONLY` = 0 (`O_RDONLY`), mode 0; `PF-FD` is `BINARY-LONG` (a C `int`). The path is passed `BY REFERENCE` as a NUL-terminated `PIC X` item (or the caller's pointer is laid over one). A negative `PF-FD` means open failed (no such file, a directory opened `O_RDONLY` then rejected by `fstat`, or no read permission) → −1, outputs untouched (criterion 5).
3. `CALL "fstat" USING BY VALUE PF-FD BY REFERENCE PF-STAT RETURNING PF-RC`. `PF-STAT` is the 144-byte `struct stat` overlay; `st_size` is the `BINARY-DOUBLE` at offset 48. Reject a non-regular file by testing `st_mode` (offset 24) against `S_IFREG`; reject `st_size` = 0 (criterion 7). On rejection, `close` the fd and return −1.
4. `CALL "mmap" USING BY VALUE 0 BY VALUE UNSIGNED SIZE 8 PF-MAP-LEN BY VALUE PF-PROT-READ BY VALUE PF-MAP-PRIVATE BY VALUE PF-FD BY VALUE SIZE 8 PF-OFFSET-0 RETURNING PF-RAW-PTR`. `PF-MAP-LEN` (the `size_t` length) and the `off_t` offset carry `SIZE 8`, so a file over 4,294,967,295 bytes is mapped in full (criterion 2–3); `PF-PROT-READ` = 1 (`PROT_READ`), `PF-MAP-PRIVATE` = 2 (`MAP_PRIVATE`). `addr`=0 and length are the C `void *`/`size_t`; `prot`/`flags`/`fd` are 32-bit ints.
5. Detect `MAP_FAILED` (criterion 6): `SET PF-FAILED TO NULL`, `SET PF-FAILED DOWN BY 1`, compare `PF-RAW-PTR` to `PF-FAILED`. On failure `close` the fd and return −1, outputs untouched. (A null return is also treated as failure.)
6. `CALL "close" USING BY VALUE PF-FD RETURNING PF-RC` to close the descriptor immediately after the successful mmap; on Linux the kernel keeps the mapping valid without the descriptor, so holding it open would leak one fd per live mapping. Record `(PF-RAW-PTR, PF-MAP-LEN)` in the Mapping_Table (criterion 4). Set `PF-MAP-PTR` to `PF-RAW-PTR`, `PF-MAP-LEN` already holds the length, `RETURN-CODE` to 0.

The caller reads bytes through the mapping with a `LINKAGE SECTION` item and `SET ADDRESS OF item TO PF-MAP-PTR`, then `SET PF-MAP-PTR UP BY n` for offsets — exactly the pattern M3/M4 use (see `docs/weight-format.md`).

#### `PF-UNMAP-FILE` — Unmap_File_Operation (Requirement 4 criteria 8–9)

Caller layer: `PF-MAP-PTR` (`POINTER`, in), `PF-MAP-LEN` (`BINARY-DOUBLE UNSIGNED`, in). Search the Mapping_Table for an entry whose pointer and length both match. If none, set −1 and release nothing (criterion 9). If found, `CALL "munmap" USING BY VALUE PF-MAP-PTR BY VALUE UNSIGNED SIZE 8 PF-MAP-LEN RETURNING PF-RC` (pointer is already 64-bit; length carries `SIZE 8`), remove the entry, and set `RETURN-CODE` to 0 (criterion 8). No `close` is needed, because the descriptor was already closed right after the mmap in the Map_File_Operation.

#### `PF-CLOCK` — Clock_Operation (Requirement 5)

Caller layer: `PF-SECONDS` (`COMP-2`, out). FFI layer: `CALL "clock_gettime" USING BY VALUE PF-CLOCK-MONOTONIC BY REFERENCE PF-TIMESPEC RETURNING PF-RC`, where `PF-CLOCK-MONOTONIC` = 1 and `PF-TIMESPEC` is two `BINARY-DOUBLE` values (`tv_sec`, `tv_nsec`). On `PF-RC` ≠ 0, set −1 and leave `PF-SECONDS` unchanged (criterion 3). Otherwise compute `seconds = tv_sec + tv_nsec / 1 000 000 000` in COBOL (criterion 1) and set `RETURN-CODE` to 0. No float-returning C function is called (criterion 4); the division is COBOL arithmetic into a `COMP-2`.

#### `PF-FLUSH` — Flush_Operation (Requirement 6 criteria 1–3)

Caller layer: no parameters. FFI layer: `CALL "fflush" USING BY VALUE 0 RETURNING PF-RC`. `fflush(NULL)` flushes every buffered stream; `BY VALUE 0` avoids the gcc pointer-type warning the spike noted. On `PF-RC` = 0 set `RETURN-CODE` to 0; on EOF/non-zero set −1 (criterion 2).

#### `PF-IS-TTY` — Is_TTY_Operation (Requirement 6 criteria 4–5)

Caller layer: `PF-IS-TTY-RESULT` (`BINARY-LONG`, out). FFI layer: `CALL "isatty" USING BY VALUE PF-FD-STDOUT RETURNING PF-TTY` with `PF-FD-STDOUT` = 1. Set the caller's item to 1 when `isatty` returns 1 (a terminal) and 0 otherwise; `RETURN-CODE` is 0 in both cases (a pipe is not an error).

#### `PF-TERM-SIZE` — Terminal_Size_Operation (Requirement 7 criteria 1–3)

Caller layer: `PF-ROWS` (`BINARY-LONG`, out), `PF-COLS` (`BINARY-LONG`, out). First test `isatty(1)`; if not a terminal, set −1 and leave the outputs unchanged (criterion 2). Otherwise `CALL "ioctl" USING BY VALUE PF-FD-STDOUT BY VALUE SIZE 8 PF-TIOCGWINSZ BY REFERENCE PF-WINSIZE RETURNING PF-RC`. `PF-TIOCGWINSZ` = 0x5413 passed `SIZE 8` because the `ioctl` request is an `unsigned long`; `PF-WINSIZE` is the 8-byte `struct winsize` (four `unsigned short`: `ws_row`, `ws_col`, `ws_xpixel`, `ws_ypixel`). On `PF-RC` ≠ 0, or either of `ws_row`/`ws_col` = 0, set −1 and leave outputs unchanged (criterion 3); otherwise copy `ws_row`→`PF-ROWS`, `ws_col`→`PF-COLS` and set `RETURN-CODE` to 0.

#### `PF-RAW-MODE` / `PF-COOKED-MODE` — Raw_Mode / Cooked_Mode (Requirement 7 criteria 4–5, 7)

Caller layer: no parameters. These use the COBOL `SYSTEM` built-in, not a C symbol, so the audit permits them:

- `PF-RAW-MODE`: `CALL "SYSTEM" USING "stty raw -echo" RETURNING PF-SYS-RC` (or the GnuCOBOL `CALL "SYSTEM"` form). `SYSTEM` returns the command's exit status.
- `PF-COOKED-MODE`: `CALL "SYSTEM" USING "stty sane" RETURNING PF-SYS-RC`, which restores canonical, echoing mode.

A non-zero exit status sets −1 and leaves the terminal mode unchanged from before the call (criterion 7). `CALL "SYSTEM"` targets the literal `SYSTEM`, which contains uppercase letters, so the FFI_Audit treats it as a COBOL program-id and does not flag it (Requirement 12 criterion 7).

#### `PF-DISCARD-INPUT` — Discard_Input_Operation (Requirement 7 criteria 6, 8)

Caller layer: no parameters. FFI layer: `CALL "tcflush" USING BY VALUE PF-FD-STDIN BY VALUE PF-TCIFLUSH RETURNING PF-RC` with `PF-FD-STDIN` = 0 and `PF-TCIFLUSH` = 0, which discards input received but not read. On `PF-RC` ≠ 0 set −1 (criterion 8); otherwise 0.

### BLAS_Test (`tests/cobol/test-blas.cob` → `build/test-blas`, Requirements 1, 2, 3, 8, 9)

A single driver running a fixed list of cases, each printing nothing on success and a `MISMATCH …` line on failure. It counts failures; at the end it prints `BLAS TESTS: all passed` and `STOP RUN` with `MOVE 0 TO RETURN-CODE` only if the count is zero, else it `STOP RUN`s with a non-zero `RETURN-CODE` (Requirements 3 criteria 7–8, 9 criteria 5–6).

Cases supply matrices and expected float32 literals from COBOL (`MOVE 2.25 TO …(1)`, as the M1 Toolchain_Test did, to avoid `VALUE` on `COMP-1`):

1. **GEMV exact case** (R1.1, R1.3): an `n × k` matrix with `n ≠ k`, both ≥ 2, all values small dyadic rationals so every product and partial sum is exact in float32; expected `y` as literals; fail if any `y[i]` differs from its literal by more than 1e-5 (absolute). Because the inputs are exact, the real tolerance is bit-identity.
2. **GEMV transpose-sensitive case** (R3.1, R3.2): a matrix whose `Wᵀ ≠ W` and constructed so that reading `W` as its transpose would move at least one `y[i]` by ≥ 1.0, far outside the 1e-5 band. A wrong transpose flag or leading dimension in the wrapper therefore fails this case loudly.
3. **GEMM shape-sensitive case** (R2.1, R2.3, R3.3): `m`, `k`, `n` pairwise different and ≥ 2, with expected `C` literals, built so that transposing `A` or `B` moves at least one `C[i,j]` by ≥ 1.0.
4. **Invalid-argument cases** (R1.6, R2.5, R3.4, R9 criterion 6): call `BL-GEMV`/`BL-GEMM` with `n`/`k`/`m` out of 1…128256 and with a null pointer, each time pre-filling the output buffer with a sentinel; confirm `RETURN-CODE` = −1 and that every byte of the output buffer is unchanged.
5. **Thread-count case** (R3.5, R8): read `OPENBLAS_NUM_THREADS` from the environment with `ACCEPT … FROM ENVIRONMENT`, call `BL-THREAD-COUNT`, and confirm the reported count equals that value (when the variable is set to a known value).
6. **Thread-invariance case** (R1.5, R3.6): compute a GEMV output on a real `2048 × 2048` matrix and compare it bit-for-bit against the output stored by the previous run under the other thread setting. A tiny matrix would not exercise threading at all, because OpenBLAS does not spin up threads for small matrices, so the case uses `2048 × 2048`. The matrix is large enough that OpenBLAS actually parallelizes the GEMV, and it does so by partitioning the output rows across threads while each `y[i]` stays a single thread's sequential dot product, so the per-element summation order does not change with the thread count and bit-identicality is the correct (not loosened) bar; if it ever fails the test reports it. The `test-blas` make target runs the binary twice, once with `OPENBLAS_NUM_THREADS=1` and once with `=4`; the first run writes its `y` bytes to a temp file, the second reads them and fails, naming both results, if any byte differs — the comparison tolerance is never widened (R3.6 is explicit about this).

The reference comparison against the numpy float32 product (R1.4, R2.4) for arbitrary finite inputs is covered by the property layer, not by hand-written literals; it uses a numpy `allclose(actual, expected, rtol=1e-4, atol=k * 1e-6)` comparison (see Correctness Properties and Testing Strategy).

### Platform_Test (`tests/cobol/test-platform.cob` → `build/test-platform`, Requirements 4–7, 9, 10)

Same pass/fail discipline as the BLAS_Test. Cases:

1. **Map a known file** (R10.1): map an existing small committed file (for example `tests/cobol/test-platform.cob` itself, or a tiny fixture), read a known byte at a known offset through `PF-MAP-PTR` laid over a `LINKAGE` `PIC X`, compare with the expected value, then `PF-UNMAP-FILE`.
2. **>4 GiB sparse map** (R4.2–4.3, R10.2): create a sparse file of exactly 4,294,967,297 bytes in a temp directory (via `SYSTEM "truncate -s 4294967297 <path>"`, or `dd seek`), write a known sentinel byte at offset 4,294,967,296, map it, read that last byte through the pointer without faulting, confirm `PF-MAP-LEN` = 4,294,967,297, unmap, and delete the file in a cleanup path that runs whether the test passed or failed so no multi-GiB file is left behind.
3. **Missing-file error** (R4.5, R10.3): call `PF-MAP-FILE` with a path that names no file; confirm `RETURN-CODE` = −1 and never dereference `PF-MAP-PTR`.
4. **Zero-byte and non-regular errors** (R4.5, R4.7): an empty temp file and a directory path each yield −1 with outputs untouched.
5. **Clock monotonicity** (R5.2, R10.4): call `PF-CLOCK` twice with no deliberate delay and confirm the second value ≥ the first.
6. **isatty on a pipe** (R6.5, R10.5): when the driver's stdout is a pipe (the normal `make` case), confirm `PF-IS-TTY` reports 0.
7. **isatty on a terminal** (R6.6, R10.6): when stdout is a terminal, confirm `PF-IS-TTY` reports non-zero. Under `make` this branch is reached by running the binary through a pseudo-terminal (`script -qec build/test-platform /dev/null`), which the `test-platform` target does as a second invocation; the pipe case stays the primary run so the success line also appears on a pipe (R10.7).
8. **Flush ordering** (R6.1, R6.3): `DISPLAY` text with no trailing newline, call `PF-FLUSH`, and (in the piped run) confirm the text reaches the pipe before later output — mirrors the spike's raw-write-after-flush probe.

Terminal size and raw/cooked/discard (R7) are exercised only under the pseudo-terminal invocation, where a controlling terminal exists; on a pipe they are expected to return −1 (size) or are skipped (mode changes), and the driver treats those as the defined not-a-terminal outcomes rather than failures.

### FFI_Audit (`tests/python/test_ffi_audit.py`, Requirement 12)

A stdlib-only Python program (same shape as the M1 Python drivers). It:

1. Enumerates git-tracked files with `git ls-files` (criterion 1); if that fails, prints a tracked-file-list error and exits non-zero (criterion 8).
2. Flags every tracked path ending in `.c` or `.h`, case-insensitively (criteria 1–2).
3. Tokenizes each COBOL file into statements rather than scanning line by line, because COBOL lets the `CALL` verb and its target literal sit on different source lines, so a line-by-line scan would miss a `CALL` on one line with the name on the next. It joins a `CALL` verb with the following tokens up to the statement terminator (period) or the next verb, then classifies the CALL target token: quoted literal vs identifier, and for a quoted literal, a lowercase-with-at-least-one-letter library symbol vs an uppercase COBOL program-id vs `SYSTEM`. The reported line number is the 1-based line where the `CALL` verb appears.
4. Classifies a CALL to a Library_Symbol as a `CALL` whose target is a quoted literal containing at least one letter and no uppercase letter (criterion 3). Scans every tracked COBOL file except the two wrappers for such calls and fails, printing path, the 1-based `CALL`-verb line and name (criterion 4). `SYSTEM` and any literal with an uppercase letter (a COBOL program-id) are permitted (criterion 7).
5. Scans the two wrappers for lowercase-literal library CALLs and fails on any name outside that wrapper's Wrapper_Allowlist, printing path, line and name (criterion 5). Allowlists: BLAS_Wrapper `{sgemv_, sgemm_, openblas_get_num_threads}`; Platform_Wrapper `{open, close, fstat, mmap, munmap, clock_gettime, fflush, isatty, ioctl, tcflush}`.
6. Scans every tracked COBOL file, wrappers included, for a Dynamic_Call (`CALL identifier` — a `CALL` whose target is a data name, not a quoted literal) and fails if one appears outside the two wrappers, printing path and line (criterion 6).
7. Prints `FFI-AUDIT TESTS: all passed` and exits 0 only when none of the above fired (criterion 9).

The classification of a CALL target (literal vs identifier; lowercase-with-letter vs program-id) is a pure function of the tokenized statement, which is what makes it property-testable (see Correctness Properties).

### Makefile rules (Requirement 11)

New variables reuse the M1 ones: `COBC := cobc`, `COBFLAGS := -x -free -fstatic-call`, `BLAS_LIB := -lopenblas`.

| Target | Depends on | Does | Final line on success |
| --- | --- | --- | --- |
| `build/test-blas` (file rule) | `cobol/blas.cob`, `tests/cobol/test-blas.cob` | `$(COBC) $(COBFLAGS) -o $@ tests/cobol/test-blas.cob cobol/blas.cob $(BLAS_LIB)` | (binary) |
| `test-blas` (phony) | `build/test-blas` | run it with `OPENBLAS_NUM_THREADS=1`, then `=4`, exit with the run's status | `BLAS TESTS: all passed` |
| `build/test-platform` (file rule) | `cobol/platform.cob`, `tests/cobol/test-platform.cob` | `$(COBC) $(COBFLAGS) -o $@ tests/cobol/test-platform.cob cobol/platform.cob $(BLAS_LIB)` | (binary) |
| `test-platform` (phony) | `build/test-platform` | run it piped, then under a pty, exit with the run's status | `PLATFORM TESTS: all passed` |
| `test-ffi-audit` (phony) | — | `$(PY) tests/python/test_ffi_audit.py` | `FFI-AUDIT TESTS: all passed` |
| `test-m1` (phony) | — | run the existing M1 test suite unchanged | (M1 suite's existing final line) |
| `test-m2` (phony) | `test-blas`, `test-platform`, `test-ffi-audit`, the M2 property drivers | run every suite in the M2_Test_Suite and the M2 property drivers; exit 0 iff all did, naming any that failed | `M2 TESTS: all passed` |
| `test` (phony) | `test-m1` then `test-m2` | run `test-m1`, then `test-m2`; exit 0 iff both did | `M2 TESTS: all passed` |

The file rules depend only on the two `.cob` inputs, so make rebuilds a binary only when its wrapper or its test changed, and recompiles only the changed wrapper (criterion 4). The compiler inputs are the `.cob` files and `-lopenblas`; no `.c` file is ever an input (criteria 1–2). On a cobc failure make stops before the run step and the binary is written to a temp name and renamed only on success, so no stale or partial `build/test-blas`/`build/test-platform` is left runnable (criterion 3). `test-m2` aggregates the statuses of every M2 suite and its property drivers, prints `M2 TESTS: all passed` only when every one exited 0, and names any that failed; it is what the M2 checkpoint runs (criteria 5–6). `test` runs `test-m1` first and `test-m2` last and exits 0 only if both did, so the final milestone gate checks M1 as well as M2 and the final line printed by `make test` is `M2 TESTS: all passed` (criterion 7). The existing M1 `make test` suite is renamed-in-spirit to `test-m1` and `make test` now aggregates `test-m1` and `test-m2`, so nothing from M1 is dropped from the final gate. The `-x` flag builds an executable; `-free` selects free-format source; `-fstatic-call` and `-lopenblas` are explained above.

## Data Models

All C structs are described as COBOL groups at the x86-64 glibc offsets; all integer items for C interop use `BINARY-LONG`/`BINARY-DOUBLE` (native-endian), never `PIC 9 COMP`.

### Mapping_Table (Platform_Wrapper `WORKING-STORAGE`)

Retained between calls because `PLATFORM` is not `INITIAL`. A fixed-capacity table is enough: the runtime maps the Weight_File and the Tokenizer_File, so a small bound (say 16) covers every milestone with margin.

```cobol
01  PF-MAP-TABLE.
    05  PF-MAP-COUNT       BINARY-LONG VALUE 0.
    05  PF-MAP-ENTRY OCCURS 16 TIMES.
        10  PF-ENT-PTR     USAGE POINTER.
        10  PF-ENT-LEN     BINARY-DOUBLE UNSIGNED.
```

Map_File_Operation appends `(ptr, len)`; Unmap_File_Operation matches on `(ptr, len)`, releases, and removes by swapping the last entry down. The file descriptor is closed immediately after a successful mmap in the Map_File_Operation and is not recorded, because on Linux the mapping stays valid without the descriptor and keeping it open would leak one fd per live mapping (Requirement 4 criterion 4).

### `struct stat` overlay (144 bytes, for `fstat`)

Only two fields are read; the rest is filler at the glibc offsets.

```cobol
01  PF-STAT.
    05  FILLER            PIC X(24).
    05  PF-ST-MODE        BINARY-LONG.        *> offset 24, st_mode (test S_IFREG = 0x8000)
    05  FILLER            PIC X(20).
    05  PF-ST-SIZE        BINARY-DOUBLE.      *> offset 48, st_size (int64)
    05  FILLER            PIC X(88).          *> to 144 bytes total
```

`st_mode` is a 32-bit field at offset 24; masking with `S_IFMT` (0xF000) and comparing to `S_IFREG` (0x8000) rejects directories and other non-regular files (Requirement 4 criterion 5). `st_size` = 0 is rejected (criterion 7). The 144-byte total and the offset-48 `st_size` are the spike's measured layout.

### `struct timespec` overlay (16 bytes, for `clock_gettime`)

```cobol
01  PF-TIMESPEC.
    05  PF-TS-SEC         BINARY-DOUBLE.      *> tv_sec  (int64)
    05  PF-TS-NSEC        BINARY-DOUBLE.      *> tv_nsec (int64)
```

Seconds are `PF-TS-SEC + PF-TS-NSEC / 1000000000` computed into a `COMP-2` (Requirement 5 criterion 1), so no float-returning C call is made (criterion 4).

### `struct winsize` overlay (8 bytes, for `ioctl TIOCGWINSZ`)

```cobol
01  PF-WINSIZE.
    05  PF-WS-ROW         BINARY-SHORT UNSIGNED.   *> unsigned short
    05  PF-WS-COL         BINARY-SHORT UNSIGNED.
    05  PF-WS-XPIXEL      BINARY-SHORT UNSIGNED.
    05  PF-WS-YPIXEL      BINARY-SHORT UNSIGNED.
```

`BINARY-SHORT UNSIGNED` is a native-endian 2-byte unsigned integer, a C `unsigned short`. `ws_row` and `ws_col` feed `PF-ROWS`/`PF-COLS`; a 0 in either is rejected (Requirement 7 criterion 3).

### BLAS scalar constants (`cobol/blas.cob` `WORKING-STORAGE`)

```cobol
01  BL-TRANS-T   PIC X VALUE "T".
01  BL-TRANS-N   PIC X VALUE "N".
01  BL-ALPHA     COMP-1.           *> set to 1.0 at run time
01  BL-BETA      COMP-1.           *> set to 0.0 at run time
01  BL-INC1      BINARY-LONG VALUE 1.
```

`BL-ALPHA`/`BL-BETA` are set with `MOVE` at run time rather than `VALUE`, because `COMP-1` `VALUE` clauses are awkward in GnuCOBOL (the M1 Toolchain_Test used the same approach). They are passed `BY REFERENCE` to Fortran BLAS as pointers to `float`.

### Caller copybooks (`cobol/copy/blas.cpy`, `cobol/copy/platform.cpy`)

These hold only the record descriptions a caller passes `BY REFERENCE` (the `BL-`/`PF-` items in the tables above), so M3/M5/M8 `COPY` them instead of re-declaring. They contain no CALL statements, so they are not a bridge and the FFI_Audit does not special-case them.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system — essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

Generated-input (property-based) testing fits M2 because the two wrappers expose pure, input-varying behaviour: the BLAS products are mathematical functions of their inputs, the file mapper is a round trip between a file and its mapped bytes, and the FFI_Audit's scan/classify step is a pure function of source text. These are checked with a property layer that generates inputs and compares against an independent reference (numpy for the products, the file itself for the mapping). Operations that only drive the OS with no input to vary (flush, isatty, terminal size/mode, thread count) are not property-tested; they are example and integration tests (see Testing Strategy).

Two points govern how the BLAS products are compared with numpy. First, numpy and OpenBLAS do not accumulate the dot products in the same order, so an exact or relative-only comparison is wrong; the properties below compare with numpy `allclose(actual, expected, rtol=1e-4, atol=k * 1e-6)`, whose absolute tolerance is scaled to the accumulation length `k` so that elements near zero are compared by absolute tolerance rather than by relative error, and the generated inputs are drawn from a sane bounded range such as [-1.0, 1.0]. Second, the universally-quantified size variables (`n`, `k`, `m`) are generated only at small sizes — roughly 1…64 — because 128256 is the legal upper bound of the input domain but cannot be allocated or generated; the large end of the domain is covered only by fixed hand-chosen cases (the `2048 × 2048` thread-invariance case, and a single large fixed shape where relevant), never by the generators.

How the COBOL wrappers are reached from a property test: thin COBOL harnesses (`build/blas-harness`, `build/platform-harness`, each a `.cob` file that only CALLs the wrapper — never a library symbol, so the FFI_Audit is satisfied) read one generated case from a binary input file and write their outputs to a binary output file. The Python property tests (using `hypothesis`, pinned in `requirements.lock`) generate the case, run the harness, and compare. Each property test runs a minimum of 100 iterations and is tagged with its design property.

### Property 1: GEMV matches the numpy float32 reference

*For any* integers `n`, `k` generated at small sizes (roughly 1…64, within the legal domain 1…128256) and any finite float32 matrix `W` (`n × k`) and vector `x` (length `k`) drawn from a bounded range such as [-1.0, 1.0], the GEMV_Operation produces a `y` that matches element-for-element the numpy float32 product `W @ x` under `allclose(y, reference, rtol=1e-4, atol=k * 1e-6)` — the absolute tolerance scaled to the accumulation length `k` so that near-zero elements are compared absolutely rather than by relative error — and sets the Result_Code to 0.

**Validates: Requirements 1.1, 1.4**

### Property 2: GEMV is bit-exact on exactly-representable inputs

*For any* `W` and `x` whose every product `W[i,j] * x[j]` and every partial sum is exactly representable in float32 (small dyadic rationals), the GEMV_Operation produces each `y[i]` bit-identical to the exact reference value, with no rounding difference.

**Validates: Requirements 1.3**

### Property 3: GEMV uses `W`, not its transpose (metamorphic)

*For any* matrix `W` with small `n, k ≥ 2` and `Wᵀ ≠ W`, the GEMV_Operation's output matches numpy's `W @ x` under `allclose(y, reference, rtol=1e-4, atol=k * 1e-6)` while failing that same comparison against numpy's `Wᵀ @ x`, proving the wrapper read the row-major matrix with the correct transpose flag and leading dimension `k`.

**Validates: Requirements 1.2, 3.1, 3.2**

### Property 4: GEMM matches the numpy float32 reference

*For any* integers `m`, `k`, `n` generated at small sizes (roughly 1…64, within the legal domain 1…128256) and any finite float32 matrices `A` (`m × k`) and `B` (`k × n`) drawn from a bounded range such as [-1.0, 1.0], the GEMM_Operation produces a `C` that matches element-for-element the numpy float32 product `A @ B` under `allclose(C, reference, rtol=1e-4, atol=k * 1e-6)` — the absolute tolerance scaled to the accumulation length `k` so that near-zero elements are compared absolutely rather than by relative error — and sets the Result_Code to 0.

**Validates: Requirements 2.1, 2.4**

### Property 5: GEMM is bit-exact on exactly-representable inputs

*For any* `A` and `B` whose every product and partial sum is exactly representable in float32, the GEMM_Operation produces each `C[i,j]` bit-identical to the exact reference value.

**Validates: Requirements 2.3**

### Property 6: GEMM computes `A B`, not a transposed variant (metamorphic)

*For any* `A` and `B` with small `m`, `k`, `n` pairwise different and each ≥ 2, the GEMM_Operation's output matches numpy's `A @ B` under `allclose(C, reference, rtol=1e-4, atol=k * 1e-6)` while failing that same comparison against the products obtained by transposing `A` or `B`.

**Validates: Requirements 2.2, 3.3**

### Property 7: BLAS products are independent of the thread count

*For any* GEMV (or GEMM) input, the output bytes produced with `OPENBLAS_NUM_THREADS=1` are byte-for-byte identical to those produced with `OPENBLAS_NUM_THREADS=4`, and the Result_Code is the same under both settings. The gate case uses a real `2048 × 2048` matrix because OpenBLAS does not spin up threads for tiny matrices, so a tiny case would pass without exercising threading; OpenBLAS parallelizes the GEMV by partitioning the output rows across threads while each `y[i]` stays a single thread's sequential dot product, so the per-element summation order does not change with the thread count and bit-identicality is the correct (not loosened) bar.

**Validates: Requirements 1.5, 3.6**

### Property 8: Result_Code is always 0 or −1

*For any* wrapper operation and any arguments, valid or invalid, the Result_Code the operation leaves in RETURN-CODE is exactly 0 or exactly −1, and never any other value.

**Validates: Requirements 9.1**

### Property 9: A failed operation leaves its outputs unchanged

*For any* wrapper operation called with invalid arguments or whose system or library call fails, the operation sets the Result_Code to −1 and leaves every one of its output parameters byte-for-byte identical to its value at entry (the `y`/`C` buffer for the BLAS products, the pointer and length for Map_File, the rows/cols for Terminal_Size, and so on).

**Validates: Requirements 1.6, 2.5, 4.5, 4.9, 7.2, 9.3**

### Property 10: Map then read reproduces the file; the mapping table round-trips

*For any* readable regular file of one or more bytes, the Map_File_Operation sets the length to the file's byte length and returns a pointer through which reading byte `i` yields the file's byte `i` for every `i`; a subsequent Unmap_File_Operation with that same pointer and length succeeds (Result_Code 0) and removes the entry, so that a second Unmap_File_Operation with the same pointer and length fails (Result_Code −1) and releases nothing.

**Validates: Requirements 4.1, 4.4, 4.8, 4.9**

### Property 11: The monotonic clock never runs backward

*For any* two successive successful Clock_Operation calls in one process run, the seconds value of the later call is greater than or equal to the seconds value of the earlier call, and the later call's Result_Code is 0.

**Validates: Requirements 5.2, 10.4**

### Property 12: The FFI_Audit flags exactly the C-source files

*For any* list of tracked file paths, the FFI_Audit flags a path if and only if its name ends in `.c` or `.h` compared case-insensitively, and flags no other path.

**Validates: Requirements 12.1**

### Property 13: The FFI_Audit classifies a CALL target correctly

*For any* COBOL `CALL` statement, the FFI_Audit classifies its target as a Library_Symbol if and only if the target is a quoted literal that contains at least one letter and no uppercase letter; a quoted literal containing an uppercase letter (including `SYSTEM`) is never a Library_Symbol, and a bare identifier target is classified as a Dynamic_Call, not a Library_Symbol.

**Validates: Requirements 12.3, 12.7**

## Error Handling

The wrappers never abort the process; every error becomes a −1 Result_Code with outputs untouched (Property 8, Property 9, Requirement 9).

- **Invalid arguments (BLAS).** Out-of-range `n`/`k`/`m` (outside 1…128256) or a null `W`/`x`/`y`/`A`/`B`/`C` pointer are rejected before any CALL to `sgemv_`/`sgemm_`; the output buffer is left as the caller filled it (Requirements 1.6, 2.5).
- **Open/stat failures (Map_File).** A null path, a missing file, a directory or other non-regular file (`st_mode` not `S_IFREG`), an unreadable file, or a zero-byte file each yield −1; any file descriptor the wrapper opened is closed before returning, so no descriptor leaks on the error path (Requirements 4.5, 4.7).
- **`mmap` failure.** `MAP_FAILED` (all bits set) is detected as distinct from NULL by `SET PF-FAILED TO NULL` / `SET PF-FAILED DOWN BY 1` and compared; a NULL return is also treated as failure. Either way the fd is closed and −1 returned (Requirement 4.6).
- **Unmap of an unknown mapping.** A pointer/length pair not found in the Mapping_Table returns −1 and releases nothing, so an accidental double-unmap or a wrong length cannot call `munmap` on memory the wrapper does not own (Requirement 4.9).
- **Clock, flush, tcflush failures.** A non-zero return from `clock_gettime`, `fflush` or `tcflush` yields −1 with the caller's output item unchanged (Requirements 5.3, 6.2, 7.8).
- **Terminal not present.** Terminal_Size on a non-terminal, or an `ioctl` that returns a 0 row/column, yields −1 with rows/cols unchanged (Requirements 7.2, 7.3).
- **`stty` non-zero exit.** Raw_Mode/Cooked_Mode read the exit status `SYSTEM` returns; a non-zero status yields −1 and the terminal mode is left as it was before the call (Requirement 7.7).
- **Thread count below 1.** `openblas_get_num_threads` returning a value below 1 yields −1 with the caller's item unchanged; the item is written only after the ≥1 check passes (Requirement 8.5).
- **Exit status.** Because every CALL to a library symbol uses `RETURNING` or `RETURNING OMITTED`, no C return value is left in RETURN-CODE by accident (Requirement 9.2); the test drivers `MOVE 0 TO RETURN-CODE` before a successful `STOP RUN`, so a passing run exits 0 (Requirement 9.4).
- **Build errors.** A cobc compile or link failure stops make before the run step, prints cobc's diagnostics unchanged, and leaves no stale or partial binary (the binary is written to a temp name and renamed only on success), so a later `make` cannot run a half-built test (Requirement 11.3).
- **Audit infrastructure.** If `git ls-files` cannot produce the tracked-file list, the FFI_Audit prints a tracked-file-list error, omits the success line, and exits non-zero rather than passing on an empty scan (Requirement 12.8).

## Testing Strategy

The gate is `build/test-blas` and `build/test-platform` passing. Two complementary layers run under `make test-m2` (the M2 checkpoint); `make test` runs `test-m1` then `test-m2`, so the final gate checks M1 as well:

**Example and integration layer — the COBOL gate drivers and shell checks.** These are what the gate runs and what a fresh clone must pass.

- `tests/cobol/test-blas.cob` → `build/test-blas`: the hand-computed GEMV exact case, the GEMV transpose-sensitive case, the GEMM shape-sensitive case, the invalid-argument cases (output buffer byte-unchanged), the thread-count case, and the thread-invariance comparison on a `2048 × 2048` matrix across the two runs the `test-blas` target performs with `OPENBLAS_NUM_THREADS=1` then `=4` (a real size, because OpenBLAS does not thread tiny matrices). Prints `BLAS TESTS: all passed` on success (Requirements 1, 2, 3, 8, 9).
- `tests/cobol/test-platform.cob` → `build/test-platform`: map a known file and read a byte, the >4 GiB sparse map (file created and deleted on pass or fail), the missing/zero-byte/directory error cases, clock monotonicity, flush ordering, and isatty — run both piped and under a pseudo-terminal (`script -qec … /dev/null`) so the terminal-size/mode/discard cases and the tty branch are exercised, and the success line is confirmed on both a pipe and a terminal. Prints `PLATFORM TESTS: all passed` on success (Requirements 4–7, 9, 10).
- Shell/integration checks for the Makefile behaviour: unchanged sources rebuild nothing and only a changed wrapper recompiles (Requirement 11.4); a cobc error leaves no runnable binary and exits non-zero (Requirement 11.3); `make test-m2` exits 0 iff every M2 suite did and names any failing suite (Requirements 11.5, 11.6); `make test` runs `test-m1` then `test-m2` and exits 0 only if both did, preserving the M1 suite in the final gate (Requirement 11.7).
- `tests/python/test_ffi_audit.py`: planted-case examples (a `.h` entry, a stray lowercase call in a non-wrapper file, a non-allowlisted call inside a synthetic wrapper, a Dynamic_Call outside the wrappers, a simulated `git ls-files` failure) plus the clean-repo run that must print `FFI-AUDIT TESTS: all passed` (Requirement 12).

**Property layer — `hypothesis`-driven, against an independent reference.** These give the "for all inputs" coverage the gate's literal cases cannot. Each property test:

- Uses `hypothesis` (pinned in `requirements.lock`); it is never reimplemented from scratch.
- Runs a minimum of 100 iterations. Following the steering's two-profile rule, a fast profile (about 50 examples) runs per task and the full profile (100+) runs at the M2 checkpoint and the final gate. The generated size variables (`n`, `k`, `m`) stay small — roughly 1…64 — because 128256 is the legal domain bound but cannot be allocated or generated; the large end of the domain is left to fixed hand-chosen cases (the `2048 × 2048` thread-invariance case, the >4 GiB map which stays a single example), not to the generators.
- Is tagged with a comment of the form **Feature: m2-cobol-wrappers, Property {number}: {property text}**.
- Implements exactly one correctness property per test.

Mapping of property tests to the properties above:

| Test (illustrative name) | Drives | Reference | Properties |
| --- | --- | --- | --- |
| `test_blas_gemv.py` | `build/blas-harness` GEMV | numpy float32 `W @ x` | 1, 2, 3 |
| `test_blas_gemm.py` | `build/blas-harness` GEMM | numpy float32 `A @ B` | 4, 5, 6 |
| `test_blas_threads.py` | harness twice (1 vs 4 threads) | byte equality | 7 |
| `test_wrapper_contract.py` | every entry, valid + invalid | Result_Code domain; sentinel buffers | 8, 9 |
| `test_platform_map.py` | `build/platform-harness` map/unmap | the generated file's bytes | 10 |
| `test_platform_clock.py` | `build/platform-harness` clock | non-decreasing invariant | 11 |
| `test_ffi_audit_classify.py` | FFI_Audit pure functions | the definitions in Requirement 12 | 12, 13 |

The numpy reference is authoritative: when the COBOL output disagrees with numpy, numpy is right until proven otherwise, and no fixture or tolerance is changed to make a test pass (project rule). The BLAS product comparisons use numpy `allclose(actual, expected, rtol=1e-4, atol=k * 1e-6)`, because numpy and OpenBLAS do not accumulate in the same order, so an exact or relative-only comparison would be wrong; the `k`-scaled absolute tolerance keeps near-zero elements from failing on relative error, and inputs are drawn from a bounded range such as [-1.0, 1.0]. The hand-written exact literal cases (exactly-representable dyadic values) keep their bit-identity / 1e-5 absolute checks unchanged. The thin harnesses CALL only the wrappers, so they do not themselves become an FFI bridge and the FFI_Audit continues to pass with them present.
