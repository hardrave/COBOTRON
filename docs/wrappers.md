# COBOL FFI wrappers: OpenBLAS and glibc

COBOTRON does all its model math in COBOL, but two things have to cross the
language boundary: the weight-matrix products (OpenBLAS) and a handful of OS
calls (glibc). Everything that talks to those libraries lives in exactly two
programs:

- `cobol/blas.cob` — program-id `BLAS`, data prefix `BL-`. The only program
  allowed to call OpenBLAS.
- `cobol/platform.cob` — program-id `PLATFORM`, data prefix `PF-`. The only
  program allowed to call glibc.

Every other COBOL program reaches a library operation by `CALL`ing one of
these wrappers' entry names. Callers copy the matching record layouts from
`cobol/copy/blas.cpy` or `cobol/copy/platform.cpy` into their own
`WORKING-STORAGE`; those copybooks hold record descriptions only, never a
`CALL`, because the wrappers are the single bridge to each library.

## The two calling layers

Two conventions appear throughout, and keeping them separate is the point of
the wrappers.

- **Caller ↔ wrapper (COBOL layer).** Ordinary COBOL. A caller does
  `CALL "BL-GEMV" USING …` with every argument `BY REFERENCE` (the COBOL
  default) and reads the result from `RETURN-CODE`. Callers never see a C
  type or a C calling convention; that is what the wrappers hide.
- **Wrapper ↔ C (FFI layer).** The wrapper calls the C or Fortran symbol,
  following the rules the FFI spike settled (`spikes/NOTES.md`). cobc emits
  `extern int f ()` for every un-prototyped external symbol and casts each
  argument itself, so the calling convention is the wrapper's responsibility.
  The load-bearing rules:
  - **Fortran BLAS is column-major, every argument `BY REFERENCE`.** A
    row-major `n × k` matrix is bit-for-bit a column-major `k × n` matrix, so
    a transpose flag plus the right leading dimension reads row-major data
    correctly. A `COMP-1` passed `BY VALUE` would be promoted to `double` and
    corrupt `alpha`/`beta`, so scalars go `BY REFERENCE` too. CBLAS and any
    float-returning BLAS function (e.g. `sdot_`) are banned — a float return
    lands in the integer register.
  - **`BY VALUE SIZE 8` on every `size_t`/`off_t`/`long`.** A `BY VALUE`
    integer is cut to 32 bits unless the `SIZE 8` phrase is present. Without
    it, mapping the 4.9 GB weight file would map too little and fault on the
    last byte. A `USAGE POINTER` passed `BY VALUE` is already 64-bit and needs
    no `SIZE` phrase.
  - **`RETURNING` or `RETURNING OMITTED` on every CALL.** A C return value
    otherwise lands in `RETURN-CODE`, which the caller reads as the result
    (and `STOP RUN` uses as the exit status). `RETURNING OMITTED` throws away
    a `void` return (the Fortran BLAS routines); a real result is captured
    into a working-storage item.
  - **`MAP_FAILED` detection.** `mmap` fails with `MAP_FAILED = (void *) -1`
    (all bits set), not `NULL`. It is built in COBOL with `SET p TO NULL` then
    `SET p DOWN BY 1`, and the mmap result is compared against it (and against
    `NULL`).
  - **Non-`INITIAL` storage for the mapping table.** `PLATFORM` is not
    declared `INITIAL`, so GnuCOBOL keeps its `WORKING-STORAGE` between calls.
    That persistence is what lets the mapping table accumulate an entry from a
    `PF-MAP-FILE` call and still have it for the matching `PF-UNMAP-FILE`. An
    `INITIAL` program would reset its storage on every entry and lose the
    table.

`ENTRY "name" USING …` declares an extra linkable symbol inside one program;
it becomes a real linker symbol only because the build uses `-fstatic-call`.
Each entry's `USING` items are `LINKAGE SECTION` records that the caller's
`BY REFERENCE` arguments are laid over. `SET ADDRESS OF <linkage item> TO
<pointer>` lays a COBOL record over a raw C address (for a mapped matrix or a
mapped file region), giving a window onto the caller's bytes with no storage
of its own.

## The Result_Code contract

Every wrapper operation reports through `RETURN-CODE`:

- `0` on success.
- `-1` on an invalid argument or a failed system/library call.

On failure the operation leaves the caller's output parameters **untouched** —
it validates first, and only writes a caller's item once the operation has
succeeded (for example `BL-THREAD-COUNT` receives the count into a
working-storage item and copies it out only after the `>= 1` check passes). A
test driver that ends with a successful `STOP RUN` does `MOVE 0 TO
RETURN-CODE` first, so no leftover value leaks into the exit status.

## COBOL ↔ C type legend

| COBOL USAGE | C type | Bytes |
| --- | --- | --- |
| `BINARY-LONG` | `int` | 4, native-endian |
| `BINARY-DOUBLE` | `int64_t` | 8, native-endian |
| `BINARY-DOUBLE UNSIGNED` | `uint64_t` / `size_t` | 8, native-endian |
| `BINARY-SHORT UNSIGNED` | `unsigned short` | 2, native-endian |
| `COMP-1` | `float` | 4 |
| `COMP-2` | `double` | 8 |
| `USAGE POINTER` | `void *` | 8 |

A plain `PIC 9(n) COMP`/`BINARY` field is big-endian in GnuCOBOL and is never
passed to C. The `BL-`/`PF-` prefixes also keep data names clear of reserved
words such as `SIZE`, `OFF`, `VALUE` and `ADDRESS`.

## BLAS wrapper (`cobol/blas.cob`, prefix `BL-`)

One unused primary entry plus three secondary entries.

### `BL-GEMV` — matrix-vector product `y = W x`

`CALL "BL-GEMV" USING BL-W-PTR BL-X BL-Y BL-N BL-K`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `BL-W-PTR` | `USAGE POINTER` | in | start of row-major float32 `W`, `n` rows × `k` cols |
| 2 | `BL-X` | `COMP-1 OCCURS k` group | in | vector `x`, length `k` |
| 3 | `BL-Y` | `COMP-1 OCCURS n` group | out | vector `y`, length `n` |
| 4 | `BL-N` | `BINARY-LONG` | in | rows `n`, 1…128256 |
| 5 | `BL-K` | `BINARY-LONG` | in | cols `k`, 1…128256 |

Validation before any CALL: `BL-N` and `BL-K` in 1…128256, and none of the
three operand addresses null. On failure: `-1`, `BL-Y` untouched, no
`sgemv_` call. `W` is a pointer because in the real runtime it is an address
inside the mapped weight file; the wrapper lays `BL-W-MAT` over it with `SET
ADDRESS OF BL-W-MAT TO BL-W-PTR`.

FFI layer — the row-major `n × k` matrix is a column-major `k × n` matrix, so
`sgemv_('T', M=k, N=n, alpha=1.0, A=W, lda=k, x, incx=1, beta=0.0, y,
incy=1)`, every argument `BY REFERENCE`, `RETURNING OMITTED`.

### `BL-GEMM` — matrix-matrix product `C = A B`

`CALL "BL-GEMM" USING BL-A-PTR BL-B-PTR BL-C-PTR BL-M BL-K BL-N`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `BL-A-PTR` | `USAGE POINTER` | in | row-major `A`, `m × k` |
| 2 | `BL-B-PTR` | `USAGE POINTER` | in | row-major `B`, `k × n` |
| 3 | `BL-C-PTR` | `USAGE POINTER` | out | row-major `C`, `m × n` |
| 4 | `BL-M` | `BINARY-LONG` | in | rows of `A`/`C`, 1…128256 |
| 5 | `BL-K` | `BINARY-LONG` | in | cols of `A` / rows of `B`, 1…128256 |
| 6 | `BL-N` | `BINARY-LONG` | in | cols of `B`/`C`, 1…128256 |

Validation: `m`, `k`, `n` in 1…128256 and all three pointers non-null; else
`-1`, `C` untouched, no CALL.

FFI layer — row-major `C = A B` is the same memory as column-major
`Cᵀ = Bᵀ Aᵀ`, so the wrapper asks Fortran for `sgemm_('N','N', M=n, N=m, K=k,
alpha=1.0, B, ldb=n, A, lda=k, beta=0.0, C, ldc=n)` — `A` and `B` swapped,
`M`/`N` swapped, leading dimensions equal to the row strides of the row-major
buffers. Every argument `BY REFERENCE`, `RETURNING OMITTED`.

### `BL-THREAD-COUNT` — OpenBLAS thread count

`CALL "BL-THREAD-COUNT" USING BL-THREADS`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `BL-THREADS` | `BINARY-LONG` | out | active OpenBLAS thread count |

`openblas_get_num_threads` returns a C `int` (safe to read; only
float-returning functions are forbidden). The result goes into a
working-storage item first; if it is `< 1` the wrapper returns `-1` and leaves
`BL-THREADS` unchanged, otherwise it copies the count out and returns `0`.

## Platform wrapper (`cobol/platform.cob`, prefix `PF-`)

One unused primary entry plus nine secondary entries. `WORKING-STORAGE` holds
the mapping table and survives between calls because the program is not
`INITIAL`.

### `PF-MAP-FILE` — map a whole file read-only

`CALL "PF-MAP-FILE" USING PF-PATH-PTR PF-MAP-PTR PF-MAP-LEN`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `PF-PATH-PTR` | `USAGE POINTER` | in | address of a NUL-terminated path |
| 2 | `PF-MAP-PTR` | `USAGE POINTER` | out | start of the mapping |
| 3 | `PF-MAP-LEN` | `BINARY-DOUBLE UNSIGNED` | out | mapped byte length |

Sequence: reject a null path pointer; `open(path, O_RDONLY, 0)` (negative fd =
failure); `fstat` into the `struct stat` overlay; reject a non-regular file
(`(st_mode >> 12) & 0xF` must be `S_IFREG`) and a zero-byte file; reject a full
table (16 live maps); `mmap(NULL, len, PROT_READ, MAP_PRIVATE, fd, 0)` with the
length and offset passed `BY VALUE SIZE 8` so a file over 4 GiB maps in full;
detect `MAP_FAILED` (and `NULL`); close the fd immediately (Linux keeps the
mapping valid without it); record `(ptr, len)` in the table; set the outputs.
Any failure leaves `PF-MAP-PTR`/`PF-MAP-LEN` untouched and returns `-1`.

The mapping table records up to 16 live `(pointer, length)` entries. Its
survival across the `PF-MAP-FILE` → `PF-UNMAP-FILE` pair is exactly why the
program must not be `INITIAL`.

### `PF-UNMAP-FILE` — release a mapping

`CALL "PF-UNMAP-FILE" USING PF-MAP-PTR PF-MAP-LEN`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `PF-MAP-PTR` | `USAGE POINTER` | in | start of the mapping to release |
| 2 | `PF-MAP-LEN` | `BINARY-DOUBLE UNSIGNED` | in | its byte length |

Searches the table for an entry matching both pointer and length. No match
(including a second unmap of the same region) returns `-1` and releases
nothing. On a match: `munmap(ptr, len)` (pointer already 64-bit, length `BY
VALUE SIZE 8`), remove the entry, return `0`. No `close` is needed — the
descriptor was closed right after the mmap.

### `PF-CLOCK` — monotonic clock in seconds

`CALL "PF-CLOCK" USING PF-SECONDS`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `PF-SECONDS` | `COMP-2` | out | reading in seconds |

`clock_gettime(CLOCK_MONOTONIC, &ts)` into the `struct timespec` overlay, then
`seconds = tv_sec + tv_nsec / 1e9` computed in COBOL — no float-returning C
function is called. Non-zero return → `-1`, `PF-SECONDS` untouched.

### `PF-FLUSH` — flush all buffered stdio streams

`CALL "PF-FLUSH"` (no parameters). `fflush(NULL)` via `USING BY VALUE 0`
(the literal `0` avoids a gcc pointer-type warning). Non-zero return → `-1`.
DISPLAY output is buffered on a pipe or file, so this must be called wherever
output has to appear immediately.

### `PF-IS-TTY` — is stdout a terminal?

`CALL "PF-IS-TTY" USING PF-IS-TTY-RESULT`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `PF-IS-TTY-RESULT` | `BINARY-LONG` | out | 1 if stdout is a terminal, else 0 |

`isatty(1)`; a pipe is not an error, so `RETURN-CODE` is `0` either way.

### `PF-TERM-SIZE` — terminal rows and columns

`CALL "PF-TERM-SIZE" USING PF-ROWS PF-COLS`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `PF-ROWS` | `BINARY-LONG` | out | terminal height in rows |
| 2 | `PF-COLS` | `BINARY-LONG` | out | terminal width in columns |

If stdout is not a terminal → `-1`, outputs untouched. Otherwise
`ioctl(1, TIOCGWINSZ, &ws)` into the `struct winsize` overlay, with the
request passed `BY VALUE SIZE 8` because an `ioctl` request is an
`unsigned long`. A failed call or a zero row/col → `-1`, outputs untouched.

### `PF-RAW-MODE` / `PF-COOKED-MODE` — terminal mode

Each takes no parameters and uses the COBOL `SYSTEM` built-in, not a C symbol:
`CALL "SYSTEM" USING "stty raw -echo opost onlcr isig quit undef susp undef"` and
`CALL "SYSTEM" USING "stty sane"`. `SYSTEM` returns the command's exit status; a
non-zero status → `-1`, mode left as it was. The literal `SYSTEM` is uppercase,
so the FFI audit treats it as a COBOL program-id and does not flag it.

`stty raw` turns off OPOST (output post-processing), so a bare `\n` the Streamer
writes does not return the cursor to column 0 and each answer line steps one
column right (the staircase). The extra `opost onlcr` tokens turn output
post-processing back on and map each `\n` to carriage-return-plus-`\n`.

`raw` also clears ISIG, which disables the signal-generating keys. The trailing
`isig quit undef susp undef` tokens re-enable signal processing but keep only
`^C`: `isig` turns ISIG back on so keyboard `^C` delivers SIGINT and quits;
`quit undef` disables `^\` so it cannot core-dump the process; `susp undef`
disables `^Z` so it cannot suspend onto a stranded alternate screen. The input
flags otherwise stay as `raw` set them (the query `ACCEPT` still reads a line)
and the output flags are unchanged.

### `PF-DISCARD-INPUT` — drop pending unread input

`CALL "PF-DISCARD-INPUT"` (no parameters). `tcflush(0, TCIFLUSH)` discards
input received but not read. Non-zero return → `-1`.

## C-struct overlays

Each C struct is a COBOL group whose fields sit at the glibc byte offsets, with
`FILLER` padding the gaps. Offsets are x86-64 glibc.

### `struct stat` → `PF-STAT` (144 bytes)

Only two fields are read; the rest is `FILLER`.

| Field | Offset | COBOL item | COBOL type |
| --- | --- | --- | --- |
| `st_mode` | 24 | `PF-ST-MODE` | `BINARY-LONG` (`int`) |
| `st_size` | 48 | `PF-ST-SIZE` | `BINARY-DOUBLE` (`int64`) |

Layout: `FILLER PIC X(24)`, `PF-ST-MODE`, `FILLER PIC X(20)`, `PF-ST-SIZE`,
`FILLER PIC X(88)` — 144 bytes total.

### `struct timespec` → `PF-TIMESPEC` (16 bytes)

| Field | Offset | COBOL item | COBOL type |
| --- | --- | --- | --- |
| `tv_sec` | 0 | `PF-TV-SEC` | `BINARY-DOUBLE` (`int64`) |
| `tv_nsec` | 8 | `PF-TV-NSEC` | `BINARY-DOUBLE` (`int64`) |

### `struct winsize` → `PF-WINSIZE` (8 bytes)

| Field | Offset | COBOL item | COBOL type |
| --- | --- | --- | --- |
| `ws_row` | 0 | `PF-WS-ROW` | `BINARY-SHORT UNSIGNED` (`unsigned short`) |
| `ws_col` | 2 | `PF-WS-COL` | `BINARY-SHORT UNSIGNED` |
| `ws_xpixel` | 4 | `PF-WS-XPIXEL` | `BINARY-SHORT UNSIGNED` |
| `ws_ypixel` | 6 | `PF-WS-YPIXEL` | `BINARY-SHORT UNSIGNED` |

## The single-bridge rule is enforced

`tests/python/test_ffi_audit.py` (the FFI audit) is not just documentation. It
walks the git-tracked files and fails on any `.c`/`.h` file, on any
lowercase-literal library `CALL` outside the two wrappers, on any library
symbol inside a wrapper that is not on that wrapper's allowlist, and on any
dynamic `CALL identifier` outside the wrappers. That keeps the repository
C-free and the two wrappers the one and only path to OpenBLAS and glibc.
