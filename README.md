# COBOTRON

COBOTRON is a local inference runtime for Llama 3.2 1B Instruct written in
GnuCOBOL: you type a question in a terminal, a 1.2B-parameter model answers, and
the math that produced the answer ran in COBOL.

## Demo

<!-- DEMO_VIDEO_URL -->

(The demo video link goes here.)

## Performance

Measured on this machine, patched build versus stock GnuCOBOL, on the project
acceptance prompt ("What is the capital of Poland?") and a longer second prompt.
The full report, environment, and exact commands are in
[docs/benchmarks.md](docs/benchmarks.md).

### Short prompt (42 prompt tokens, 7 emitted)

| Build | Threads | Decode (tok/s) | Time to first token (s) |
| --- | --- | --- | --- |
| stock | 12 | 0.0342 | 867 |
| stock | 1 | 0.0414 | 729 |
| patched | 12 | 3.41 | 11.1 |
| patched | 1 | 3.79 | 11.0 |

At the launcher's `OPENBLAS_NUM_THREADS=$(nproc)` setting (12 threads here), the
patched build decodes at 3.41 tok/s against the stock build's 0.0342 tok/s: a
**99.5x** decode speedup. This is the like-for-like headline, both rows measured
on the same host, same prompt, and same thread setting, by the same external
wall-clock method.

### Long prompt (161 prompt tokens, 8 emitted, 8 threads)

| Build | Threads | Decode (tok/s) | Method |
| --- | --- | --- | --- |
| patched | 8 | 3.18 | external stream (wall clock), measured today |
| stock | 8 | 0.01 | internal timers (M7a, not re-measured) |

The patched build decodes at 3.18 tok/s against the M7a stock figure of
0.01 tok/s, a decode speedup of **at least 212x**. This one is a lower bound, not
a like-for-like result: the stock figure is the M7a number (shown to two
decimals, so its true value is below 0.015) measured with the runtime's own old
internal timers, not re-measured here. A single stock long-prompt run takes
hours, so it is quoted from history rather than run again; the real speedup is
larger than 212x.

## Quick start

Prerequisites:

- A Linux machine (x86-64, developed on Ubuntu 24.04).
- A Hugging Face token for the gated checkpoint, in `HF_TOKEN` or a `.hf_token`
  file at the repository root.
- Enough free disk for the weights (the float32 checkpoint is about 5 GB).
- Time: the toolchain build and the weight/tokenizer conversion are slow,
  one-time steps. See [docs/toolchain.md](docs/toolchain.md).

Install from the repository root:

```sh
./install.sh
```

The installer orchestrates the existing make targets in order:
`make bootstrap`, `make download`, `make convert`, and `make build/cobotron`,
announcing each step and stopping on the first failure.

Then run the terminal interface:

```sh
scripts/cobotron-tui.sh
```

## How it works

The runtime turns a prompt into streamed tokens through these stages, in order:

1. **Chat template** wraps your question in the Llama 3 chat format.
2. **Tokenizer** encodes the text to token ids (UTF-8, byte-level BPE).
3. **Embedding** looks up each id's hidden vector.
4. **16 transformer layers**, each: RMSNorm, RoPE, attention with a KV cache,
   then a SwiGLU feed-forward block.
5. **Final RMSNorm and the output projection** produce logits over the vocabulary.
6. **Sampler** picks the next id (greedy for the acceptance prompt, or seeded
   sampling).
7. **Detokenizer** turns the id back into text, which is **streamed** to the
   terminal a token at a time, and the id is appended to drive the next step.

## The no-C rule

The only C the runtime calls is OpenBLAS (for the weight-matrix products) and
glibc (for a handful of OS calls: mmap, clock, flush, terminal control). Those
foreign calls live in exactly two files: [cobol/blas.cob](cobol/blas.cob) for
OpenBLAS and [cobol/platform.cob](cobol/platform.cob) for glibc. Nothing else in
the runtime leaves COBOL; there is no C source in this repository.

## Why `-fnative-float` exists

Stock GnuCOBOL compiles every `COMP-1`/`COMP-2` arithmetic operation into
`cob_decimal_*` GMP decimal-runtime calls, about 0.7 microseconds per operation.
On per-token float math that is ruinously slow. The M7b compiler patch adds an
opt-in `cobc -fnative-float` flag that lowers pure `COMP-1`/`COMP-2` arithmetic
and the transcendental intrinsics to inline IEEE-754 math and libm calls instead.
A float microbenchmark runs 757x faster with the patch; see
[docs/benchmarks.md](docs/benchmarks.md) for the per-operation cost and the
measurement. The patch is why the runtime is usable at all.

## Testing

`make test` is the suite entry point: it runs the COBOL and Python test drivers,
the parity tests against Hugging Face, and the documentation guard. See
[docs/testing.md](docs/testing.md) for the layout and how to run a single test.

## How I used Kiro

COBOTRON was built milestone by milestone with Kiro specs, steering, and hooks:

- **Specs** under [.kiro/specs/](.kiro/specs/) hold the requirements, design, and
  task list for each milestone, for example
  [.kiro/specs/m10-docs-refresh/design.md](.kiro/specs/m10-docs-refresh/design.md).
- **Steering** under [.kiro/steering/](.kiro/steering/) carries the standing
  rules, for example the calling conventions in
  [.kiro/steering/tech.md](.kiro/steering/tech.md).
- **Hooks** under [.kiro/hooks/](.kiro/hooks/) guard the invariants on save, for
  example [.kiro/hooks/no-c-source.json](.kiro/hooks/no-c-source.json), which
  blocks any C source from entering the repository.

## Limitations

- COBOTRON runs a 1B-parameter model. It often returns wrong or weak answers; it
  is a demonstration of running the math in COBOL, not a capable assistant.
- CPU-only. There is no GPU path.
- Linux-only (x86-64).
- The model weights are not included. The checkpoint is gated on Hugging Face and
  needs a token.
- Usable only with the patched compiler; the stock build is too slow to be
  practical.
- The block-character logo has a fixed width, so the TUI needs a terminal at
  least that wide, wider than an 80-column screen, or the logo wraps.

## License

The COBOTRON project is distributed under the MIT License (see the `LICENSE`
file). The M7b GnuCOBOL compiler patch modifies GnuCOBOL, which is GPL, so that
patch is distributed under GPL terms.
