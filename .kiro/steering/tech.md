---
inclusion: always
---

# Tech

## Runtime

- GnuCOBOL 3.x, free-format source (`cobc -free`). Ubuntu 24.04 ships 3.1.2 as `gnucobol3`.
- OpenBLAS (`libopenblas-dev`, 0.3.26, 32-bit integer interface) for the weight-matrix products, CALLed straight from COBOL.
- glibc called straight from COBOL for the OS calls: open/fstat/mmap/munmap/close for the weight file, `clock_gettime(CLOCK_MONOTONIC)`, `fflush(NULL)`, later terminal control.
- No C source in this repository. If a task looks like it needs C, stop and say so instead of writing it.

## Calling C from COBOL (settled by the spike, details in `spikes/NOTES.md`)

cobc calls every external function without a C prototype (`extern int f ();`) and casts each argument itself. That causes all of the rules below.

- Compile flags: `cobc -x -free -fstatic-call ... -lopenblas`. Without `-fstatic-call`, libcob looks for a COBOL module named after the function at run time and fails with "module not found".
- BLAS: use the Fortran interface only (`sgemv_`, `sgemm_`) and pass every argument BY REFERENCE. Do not use CBLAS. A COMP-1 passed BY VALUE is promoted to double, and CBLAS then reads alpha/beta as 0.
- Do not call C functions that return a float or double (e.g. `sdot_`). cobc reads the integer return register, so the result is wrong. Get dot products from `sgemv_`/`sgemm_` or compute them in COBOL.
- Fortran BLAS is column-major. A row-major `M x K` matrix is a column-major `K x M` one, so row-major `y = A x` is `sgemv_('T', K, M, 1, A, K, x, 1, 0, y, 1)`. The hidden Fortran string-length argument is not needed.
- Types: `BINARY-LONG` = C `int`, `BINARY-DOUBLE` = `int64_t`, `BINARY-DOUBLE UNSIGNED` = `uint64_t`/`size_t`, `COMP-1` = `float`, `COMP-2` = `double`, `USAGE POINTER` = `void *`. Never pass `PIC 9 COMP`/`BINARY` fields to C. They are big-endian in GnuCOBOL.
- Integers BY VALUE are passed as 32-bit unless the CALL says otherwise. Every `size_t`, `off_t`, `ssize_t`, `long` argument must be written `BY VALUE SIZE 8 x` or `BY VALUE UNSIGNED SIZE 8 x`. Without it, an mmap of a file larger than 4 GiB maps too little and crashes on access. POINTER items BY VALUE are already 64-bit.
- Every CALL to C has `RETURNING <item>` or `RETURNING OMITTED`. Without one, the C return value (garbage for `void` functions) lands in RETURN-CODE, which STOP RUN uses as the exit status. Set `MOVE 0 TO RETURN-CODE` before a successful STOP RUN.
- C strings: `Z"..."` literals or a NUL-terminated PIC X item. C structs: COBOL groups at the right offsets (x86-64 `struct stat` is 144 bytes, `st_size` int64 at offset 48; `struct timespec` is two int64).
- Memory from C (mmap): `RETURNING` a POINTER, then `SET ADDRESS OF <linkage item> TO ptr`. Use `SET ptr UP BY n` for offsets. `MAP_FAILED` is all bits set (`SET p TO NULL`, `SET p DOWN BY 1`).
- stdout: DISPLAY output is buffered on pipes and files. Call `fflush` `USING BY VALUE 0` wherever output must appear now (each streamed token).

## Offline tooling

- Python 3.12 in `.venv` (`make venv`): `torch==2.6.0` (CPU wheel), `transformers==4.48.3`, `safetensors`, `numpy`, `tokenizers`, `hypothesis` (property-based tests). Pin these; the reference numbers depend on them.
- Used only for: downloading the checkpoint, inspecting `config.json`, converting weights and the tokenizer into our own binary files, generating reference tensors and fixtures, and the test harness. Never at inference time.

## Model

Llama 3.2 1B Instruct from Hugging Face (`meta-llama/Llama-3.2-1B-Instruct`; `unsloth/Llama-3.2-1B-Instruct` is an ungated mirror with the same weights). Architecture constants, to be confirmed against `config.json` in M1 and then treated as fixed: hidden 2048, 16 layers, 32 heads, 8 KV heads, head_dim 64, intermediate 8192, vocab 128256, RMSNorm eps 1e-5, RoPE theta 500000 with Llama 3 scaling (`rope_type` `llama3`, factor 32.0, low_freq_factor 1.0, high_freq_factor 4.0, original_max_position_embeddings 8192), SiLU activation (`hidden_act` `silu`), tied input/output embeddings. Special tokens: `<|begin_of_text|>` 128000, `<|end_of_text|>` 128001, `<|start_header_id|>` 128006, `<|end_header_id|>` 128007, `<|eot_id|>` 128009.
We use the unsloth mirror; its `config.json` has `eos_token_id` 128009 only, while upstream lists more ids, so the stop ids are taken from `generation_config.json` (`[128001, 128008, 128009]`).

Model files live under `models/` (git-ignored): the downloaded checkpoint and the converted files COBOL reads. The layout of those files is decided in M1 and documented under `docs/`.

## Terminal UI (M8)

The green-screen TUI is drawn purely with ANSI escapes, no ncurses and no new foreign call. `cobol/output-router.cob` (prefix `OR-`) is the only runtime program that writes an escape byte; everything else (`tui.cob`, `streamer.cob`, `cobotron.cob`) asks for its bytes through an `OR-` entry. The one permitted exception is the launcher trap in `scripts/cobotron-tui.sh`, which holds the alt-screen-leave and scroll-reset sequences so it can recover the terminal when the binary is killed; the router-invariant scan (`tests/python/test_m8b_router_scan.py`) excludes the launcher.

M8b makes it a full-screen application. The Output_Router gained seven full-screen entries, each gated by the Color_Switch so `--no-color`/Plain_Mode writes zero escape bytes: `OR-ALT-ENTER`/`OR-ALT-LEAVE` (enter/leave the alternate screen, `ESC[?1049h`/`ESC[?1049l`), `OR-SCROLL-REGION`/`OR-SCROLL-RESET` (set/reset the DECSTBM scroll band, `ESC[{top};{bottom}r`/`ESC[r`), `OR-CURSOR-POS` (absolute cursor placement, `ESC[{row};{col}H`), and `OR-CURSOR-SAVE`/`OR-CURSOR-RESTORE` (the two-byte DECSC/DECRC `ESC7`/`ESC8`, which save/restore the cursor position and the current SGR together). Behaviour: the COBOTRON logo is a pinned header centered at the top (rows 1..6, left pad = clamped floor of `(cols - trimmed-logo-width) / 2`) that never scrolls; a live prefill/decode tok/s panel sits under it and is rewritten in place once per emitted token, computed only from the generator's existing counters and `PF-CLOCK` (no new timing primitive); the conversation streams in a scroll region below. Full-screen teardown is a run-once ordered sequence on every exit path (normal, error, kill backstop): reset the region, leave the alt screen, restore the default cursor, reset SGR, then flush.

## Build and run

`make` is the entry point. Targets appear as the roadmap progresses; `make help` lists them. Tests are shell scripts and small COBOL/Python programs under `tests/`, run by `make test`. Threads for OpenBLAS come from `OPENBLAS_NUM_THREADS`.
