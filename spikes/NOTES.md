# Spike: calling OpenBLAS and glibc from GnuCOBOL without C

Date: 2026-11-02. Machine: Ubuntu 24.04, GnuCOBOL 3.1.2, gcc 13.3, glibc 2.39,
OpenBLAS 0.3.26 (pthread build, 32-bit integer interface).

## Verdict

The project can be done without any C source. COBOL can call OpenBLAS and
glibc directly. Two traps hide in how cobc passes arguments, and both have a
COBOL-only workaround (see "Rules" below).

## How to reproduce

```sh
mkdir -p build
cobc -x -free -fstatic-call -o build/spike-ffi spikes/spike-ffi.cob -lopenblas
OPENBLAS_NUM_THREADS=1 ./build/spike-ffi | cat; echo "exit=${pipestatus[1]}"
```

Piping through `cat` matters: it makes stdout a pipe, which is fully buffered,
so the flush test means something.

Output of the final run (exit 0):

```text
sgemv_ (Fortran ABI, all BY REFERENCE), expect -1, 0.5:
  y(+0000000001) =    -1.000000
  y(+0000000002) =     0.500000
cblas_sgemv (float alpha/beta BY VALUE), expect -1, 0.5:
  y(+0000000001) =     0.000000
  y(+0000000002) =     0.000000
open(/etc/hostname) fd =                   3
fstat rc =                   0
st_size  =                   2
mmap ok, address 0x00007bd6aaa27000
first bytes as text: [l
]
first bytes as decimal: 108  10
munmap rc =                   0
big file st_size =          2471645608
big file u64 at offset 0 =               16800
big file last 4 bytes:  26  64  32  64
munmap rc =                   0
...
clock_gettime rc =                   0
t2 - t1 around one sgemv_ (ns) =                6499
NO ADVANCING text then fflush -> RAW write(1) after fflush
fflush rc =                   0
exit=0
```

The "big file" lines map the 2.47 GB `model.safetensors`. The header length
(16800) and the last four bytes (26 64 32 64) match `od` and `tail` run on the
same file.

## What worked

- **OpenBLAS `sgemv_` (Fortran interface).** All arguments BY REFERENCE. It
  gives the exact answer, also with `OPENBLAS_NUM_THREADS=4`.
- **open, fstat, mmap, munmap, close.** `fstat` is a real exported symbol since
  glibc 2.33, so no `__fxstat` workaround is needed. A 5 GiB sparse test file
  mapped and its last byte was readable (with `SIZE 8`, see below).
- **Reading mapped memory.** A LINKAGE SECTION item has no storage of its own.
  `SET ADDRESS OF item TO pointer` places it on top of any address, and
  `SET pointer UP BY n` does 64-bit pointer arithmetic.
- **clock_gettime(CLOCK_MONOTONIC).** Works. One 2x3 sgemv_ takes a few
  microseconds.
- **fflush(NULL).** Works. A probe without fflush showed the ordering problem
  it fixes: on a pipe or file, DISPLAY output stays in the stdio buffer, and a
  raw `write(1, ...)` overtakes it. After `fflush`, the order is correct.
  Streaming tokens in M8 will need an fflush after each token.

## What did not work, and why

All of these come from one fact. cobc never sees a C prototype for the function
it calls. It writes `extern int f ();` (or `extern void * f ();` for RETURNING
POINTER) and casts each argument itself. The generated C was inspected with
`cobc -C`.

1. **`cblas_sgemv` returns zeros.** cobc passes a COMP-1 BY VALUE as a C
   `float`. Because the call has no prototype, C promotes it to `double`.
   CBLAS reads the low 32 bits of the double 1.0, which are all zero, so
   alpha = 0 and y = 0. **Use the Fortran interface (`sgemv_`, `sgemm_`), where
   every argument is a pointer.**
2. **BLAS functions that return a float are unusable.** `sdot_` RETURNING COMP-1
   gave 0 instead of 14. The float comes back in a floating-point register, but
   cobc reads the integer return register. Compute dot products with
   `sgemv_`/`sgemm_`, or in COBOL.
3. **8-byte integers BY VALUE are silently cut to 32 bits.** Without a `SIZE`
   phrase, cobc casts every BY VALUE integer to `cob_s32_t`, even for a
   BINARY-DOUBLE. The 2-byte test file hid this. With a 5 GiB length,
   `mmap(... len ...)` succeeded but mapped only the low 32 bits of the length,
   and touching the last byte crashed with SIGSEGV. **Write
   `BY VALUE SIZE 8 x` (or `BY VALUE UNSIGNED SIZE 8 x`) for every `size_t`,
   `off_t`, `ssize_t` or `long` argument.** POINTER items BY VALUE are passed at
   full width without help.
4. **Exit code 1 from a program that worked.** When a CALL has no RETURNING,
   cobc stores the C return value in the special register RETURN-CODE. STOP RUN
   exits with RETURN-CODE. Here the last `write` returned 1. For `void`
   functions such as `sgemv_`, the stored value is whatever happened to be in
   the register. Use `RETURNING OMITTED` or `RETURNING <item>` on every CALL to
   C, and `MOVE 0 TO RETURN-CODE` before STOP RUN.
5. **Dynamic CALL fails.** Without `-fstatic-call`, libcob looks for a COBOL
   module named `sgemv_` at run time and stops with
   `libcob: error: module 'sgemv_' not found`. With `-fstatic-call`, the linker
   resolves the names against `-lopenblas` and libc.

## Smaller things learned

- `BINARY-LONG` (4 bytes) and `BINARY-DOUBLE` (8 bytes) are native-endian, so
  they match C `int` and `int64_t`. A plain `PIC S9(9) COMP`/`BINARY` field is
  big-endian in GnuCOBOL by default. Do not use those for C interop.
- `COMP-1` is a C `float`, `COMP-2` is a C `double`. Arrays are
  `05 X COMP-1 OCCURS n TIMES` under a group item; pass the group BY REFERENCE.
- `Z"text"` is a literal with a NUL terminator, i.e. a C string.
- C structs are described as COBOL groups at the right offsets. For x86-64
  glibc, `struct stat` is 144 bytes with `st_size` (int64) at offset 48, and
  `struct timespec` is two int64 values.
- `MAP_FAILED` is `(void *) -1`. In COBOL: `SET p TO NULL`, then
  `SET p DOWN BY 1`, then compare.
- `fflush` is the only one of these functions that cobc sees a real prototype
  for, because the generated C includes `<stdio.h>`. Passing a NULL POINTER item
  gives a gcc type warning. `BY VALUE 0` gives none.
- Fortran BLAS is column-major. A row-major `M x K` matrix is the same memory
  as a column-major `K x M` matrix, so `y = A x` for row-major `A` is
  `sgemv_('T', K, M, 1, A, K, x, 1, 0, y, 1)`. OpenBLAS's `sgemv_` does not read
  the hidden Fortran string-length argument, so it can be left out.
- `OFF` is a reserved word (as are `SIZE`, `VALUE`, `ADDRESS` and many others).
  cobc reports "unexpected OFF" when it is used as a data name. Module
  prefixes (`WL-`, `TK-`) avoid most collisions.
- The `"_FORTIFY_SOURCE" redefined` warning comes from Ubuntu's gcc defaults
  combined with cobc's own flags. It is harmless.
- cobc warns "duplicate USING BY REFERENCE item" when the same item is passed
  twice (for example `lda` and `m` both 3). That is harmless, but separate items
  per argument make calls easier to read.

## Not tested yet

- Terminal control (tcgetattr/tcsetattr, ioctl TIOCGWINSZ). It is needed in M8
  and belongs in the M2 wrapper tests. The same rules should apply: structs as
  groups, ints BY VALUE, `ioctl` request codes with `SIZE 8`.
- `sgemm_`. It has the same calling convention as `sgemv_` and should behave
  the same way, but it has not been called yet.

# M1: bugs the tests caught, and two checkpoint quirks

Date: 2026-11-02.

These are notes from building M1 (download, conversion, fixtures). The
property tests found three real bugs in the Python tools, and the checkpoint
itself had two surprises. Written down so M2 onward does not relearn them.

## Bugs the tests found

- **Duplicate vocab keys swallowed by `json.loads`.** The tokenizer converter
  checks that no two Regular_Tokens have the same bytes. The GPT-2 byte table
  is one-to-one, so the only way to hit this is the same key written twice in
  `model.vocab`. But `json.loads` keeps only the last value of a repeated key,
  so the check could never fire. Fix: parse `tokenizer.json` with an
  `object_pairs_hook` that records every overwritten key, and feed those back
  into the duplicate check.
- **`False == 0` in the fixture writer.** `write_fixture` refuses to overwrite
  an existing fixture whose content differs. It compared old and new with
  Python `==`, where `False == 0` and `True == 1`. So a change from `false` to
  `0` (a different JSON file) looked identical and would have been written over
  silently. Fix: compare as JSON (`serialize(a) == serialize(b)`), so a
  type change counts as a difference. The same blind spot was in the
  field-diff helper.
- **NaN in the greedy argmax.** `argmax_lowest` picks the lowest index among
  the maximum logits. On a NaN logit it crashed with an unexplained
  `IndexError`, because torch's `max()` returns NaN and nothing compares equal
  to it. Fix: refuse NaN logits with a clear message. The real logits never
  contain NaN, but the property test generates them.

## Checkpoint quirks

- **Host name "l".** This machine's host name is a single letter, `l`. The
  determinism tests wanted to prove the converted files carry no host name,
  but `l` occurs by chance in almost any tensor name or English text, so a
  literal search could never pass. Fix: the determinism tests run their second
  pass inside `unshare --user --map-root-user --uts` with a random fake host
  name (`cobotron-det-host-<hex>`) and search for that instead. The real host
  name is only searched when it is at least 6 bytes; otherwise a NOTE line
  explains it is covered by the fake-host pass.
- **eos differs between config.json and generation_config.json.** We use the
  ungated unsloth mirror of Llama 3.2 1B Instruct. Its `config.json` has
  `eos_token_id` 128009 only, while `generation_config.json` has
  `[128001, 128008, 128009]`. Upstream meta-llama lists more in config.json.
  Decision: the generation stop set comes from `generation_config.json`, not
  `config.json`, here and in the M6 COBOL generation loop. The config check
  was changed to match: `config.json` must contain 128009, and
  `generation_config.json` must be exactly `[128001, 128008, 128009]`.

# M2: the segfault that taught us GOBACK, and two housekeeping notes

Date: 2026-11-04.

Notes from building the M2 wrappers (cobol/blas.cob, cobol/platform.cob).

## The platform.cob segfault: ENTRY fell through into the next paragraph

PF-MAP-FILE crashed with SIGSEGV, but only when another entry was called right
after it. The cause was control flow, not the mmap call. COBOL does not stop at
the end of a paragraph or an ENTRY: it keeps running straight into whatever code
comes next in the file. PF-MAP-FILE had no GOBACK at its end, so after it
finished its own work it ran on into the next paragraph's code with the wrong
data set up, and fell over.

Fix: every ENTRY ends with its own GOBACK, and all the helper paragraphs are
placed after the last ENTRY, not between entries. GOBACK returns to whoever
CALLed the entry; without it there is nothing to stop execution from spilling
into the following lines. This is now one of the rules in the foreign-calls
steering note.

## Two FFI-audit exceptions, and why they exist

The FFI audit (tests/python/test_ffi_audit.py) insists every library call live
in one of the two wrappers. Two older COBOL files are exempt from that CALL
scan, because they were written before the wrappers existed and call libraries
directly on purpose:

- spikes/spike-ffi.cob, the throwaway FFI probe from M0 (the spike above).
- tests/cobol/test-toolchain.cob, the M1 toolchain smoke test.

The exemption is only from the "all library calls go through a wrapper" scan.
The no-C-source rule still applies to both, and every other COBOL file,
including the two wrappers themselves, is audited in full. New exceptions are
not added without asking first.

## When the save hooks actually run

The two PostFileSave hooks (cobc syntax check, FFI audit) fire when the file is
saved in the editor, by a person. They do not fire on edits the agent makes to a
file. So after the agent changes a .cob file, open it and save it to see the
hook output, or run the commands by hand. The PreToolUse no-C-source hook is
different: it runs on the agent's write attempts and blocks any .c/.h file
before it is created.

## M7a: where the time actually goes

Ran the benchmark (tools/bench.py, make bench). About 0.02 to 0.06 tokens a
second, so several seconds per token, like we expected.

Two things pin it on the COBOL float math, not OpenBLAS:

- Threads do not help. The acceptance prompt at 8 threads is slower than at 1
  thread, 0.89x on prefill and 0.93x on decode. If BLAS were the bottleneck
  more threads would speed it up. They do not, so the time is in the serial
  COBOL scalar math around the matrix calls, not inside BLAS.

- cobc -C on rmsnorm.cob shows why. The sum-of-squares COMPUTE on COMP-2
  fields does not become C double math. It becomes a chain of
  cob_decimal_set_field, cob_decimal_mul, cob_decimal_add,
  cob_decimal_get_field. That is GMP arbitrary-precision decimal, roughly
  0.7 microseconds per op, for every single float multiply and add in the
  hot loops.

So the stock compiler turns every float COMPUTE into decimal library calls.
That is the cost. Numbers and the generated C excerpt are in
docs/benchmarks.md. The decision about it is in the roadmap.

# M8 question: does libcob restore the terminal when killed by a signal?

Date: 2026-11-23. Same machine (GnuCOBOL 3.1.2).

## Question

The TUI will put the terminal in raw, no-echo mode (the runtime does this in
PF-RAW-MODE with `stty raw -echo`) and restore it with `stty sane` on a clean
exit. If a SIGTERM or SIGHUP arrives first, does GnuCOBOL's runtime run any
cleanup that puts the terminal back, or does the process die leaving the
terminal raw?

## Answer

libcob catches SIGTERM and SIGHUP, but its cleanup does NOT touch the
terminal. The process dies with the terminal still in raw, no-echo mode. The
program is on its own for restoring it.

## The probe

`spikes/tty-signal.cob` sets raw mode the same way PF-RAW-MODE does
(`stty raw -echo` via the SYSTEM builtin, which acts on fd 0), prints the
marker `RAW-SET`, then blocks forever in glibc `pause()`. It never restores
the terminal, so whatever state the terminal is left in is libcob's doing.

We cannot test this from the agent's shell, which has no real terminal, so
`spikes/tty-signal-probe.py` allocates a pseudo-terminal, runs the probe
attached to the slave side, records the slave's termios, kills the probe, and
reads the slave's termios again. termios state belongs to the pty, not the
process, so it survives the child's death and shows exactly what the terminal
was left in.

```sh
cobc -x -free -fstatic-call -o build/tty-signal spikes/tty-signal.cob
.venv/bin/python spikes/tty-signal-probe.py build/tty-signal
```

## What happened

Both signals, same result (ECHO and ICANON are the canonical/echo bits; both
off means raw):

```text
=== kill with SIGTERM ===
  before raw mode : ECHO on, ICANON on   (cooked)
  raw mode set    : ECHO OFF, ICANON OFF (RAW)
  process exit    : exited (status 15)
  libcob/output   : ['caught signal (signal SIGTERM)']
  after death     : ECHO OFF, ICANON OFF (RAW)   <-- NOT restored
=== kill with SIGHUP ===
  ... libcob/output: ['caught signal (signal SIGHUP)']
  after death     : ECHO OFF, ICANON OFF (RAW)   <-- NOT restored
```

Raw bytes written to the terminal on the way down (stdout+stderr), exact text:

```text
b'RAW-SET\n\ncaught signal (signal SIGTERM)\n\n'
b'RAW-SET\n\ncaught signal (signal SIGHUP)\n\n'
```

So libcob 3.1.2 DOES install handlers for SIGTERM and SIGHUP by default: it
prints `caught signal (signal <NAME>)` to stderr, runs its own termination
routines (closing files and the like), and exits with the signal number as the
status (15 for SIGTERM, 1 for SIGHUP). Note the status is a normal exit code,
not death-by-signal: libcob swallowed the signal and called exit itself. But
none of that cleanup restores the terminal, because the raw mode was set behind
libcob's back (stty / termios), which libcob knows nothing about. The pty is
left ECHO OFF / ICANON OFF. In a real session that means the shell you drop
back to has no echo and no line editing until you blindly type `stty sane`.

(SIGINT is not tested here. `stty raw` clears ISIG, so a keyboard Ctrl-C does
not raise SIGINT while raw; a `kill -INT` would, and is expected to behave like
the two above. Verify in M8 if we rely on it.)

## What this means for M8

We must restore the terminal ourselves; libcob will not. Two workable options,
decide in the M8 spec:

- A launcher script that always restores on the way out, regardless of how the
  binary died: `trap 'stty sane' EXIT INT TERM HUP` before running the binary.
  Simple and robust, and M8 already calls for a launcher script. The caveat is
  the signal must reach the launcher or the child; a `kill -9` of the child
  still leaves the trap in the parent to run `stty sane`.
- Install our own SIGTERM/SIGHUP/SIGINT handler (sigaction) that restores the
  terminal and then exits. This must be set up after libcob's own handlers, i.e.
  at the start of PROCEDURE DIVISION, so it overrides them. It also needs a
  C-callable handler; a GnuCOBOL program entry is a C function, so its address
  can in principle be passed to sigaction, but that path is unproven and would
  need its own spike. The launcher trap avoids that risk, so prefer it unless
  the TUI needs in-process cleanup (e.g. leaving the alternate screen buffer).

COBOL feature touched, for the record: glibc `pause()` suspends the process
until a signal is delivered; the probe loops it so that if a handler ever
returned instead of exiting, the process would not spin and the harness would
see the signal was swallowed. Here libcob exits, so pause() never returns.
