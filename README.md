# COBOTRON

An LLM inference engine. Written in COBOL.

<!-- DEMO_VIDEO_URL -->

COBOTRON runs Llama 3.2 1B Instruct (16 transformer layers) as a local,
single-turn chat model, and every arithmetic step of the forward pass runs in
GnuCOBOL. There is no C in the runtime: the only foreign code it calls is
OpenBLAS for the weight-matrix products and a handful of glibc system calls,
reached through two COBOL wrapper files. On the project acceptance prompt its
output matches float32 Hugging Face `transformers` token for token.

It decodes at 3.41 tok/s on a laptop CPU, **99.5x** faster than the same program
built with the stock COBOL compiler — see [Performance](#performance).

## See it run

```
$ build/cobotron --prompt "What is the capital of Poland?" --no-tui
The capital of Poland is Warsaw.
```

## By the numbers

Every figure here is counted from the repository; run the command to check it.

- **8,087 lines of COBOL** across **19 `.cob` programs** (plus 15 copybooks,
  10,792 lines in all) —
  `find cobol -name '*.cob' -print0 | xargs -0 wc -l | tail -1`
- **13 distinct foreign calls**, all confined to two files: OpenBLAS (`sgemv_`,
  `sgemm_`, `openblas_get_num_threads`) and glibc (`open`, `close`, `fstat`,
  `mmap`, `munmap`, `clock_gettime`, `fflush`, `isatty`, `ioctl`, `tcflush`) —
  `grep -rhoE 'CALL "[a-z][a-zA-Z0-9_]*"' cobol/blas.cob cobol/platform.cob | sort -u`
- **15 Kiro specs** (`ls -d .kiro/specs/*/ | wc -l`), **6 steering files**
  (`ls .kiro/steering/`), **3 hooks** (`ls .kiro/hooks/`)
- **Tests: 28 COBOL, 80 Python, 35 shell** — `ls tests/cobol/*.cob | wc -l`,
  `ls tests/python/test_*.py | wc -l`, `ls tests/integration/*.sh | wc -l`

## Why

COBOL was designed in 1959 and it still runs banks, payroll and public services.
The code is not going away, but the people who know it are. I wanted to see if
one developer with Kiro can build something modern in it, and I did not know
COBOL when I started.

## Built with Kiro

COBOTRON was built milestone by milestone with Kiro specs, steering, and hooks.
Each milestone is one spec with a gate — a command that had to pass before the
next milestone began.

| # | Milestone | Spec | Gate |
| --- | --- | --- | --- |
| M1 | Toolchain, model download, conversion to our binary formats, acceptance fixture | [m1-toolchain-conversion](.kiro/specs/m1-toolchain-conversion/requirements.md) | `make convert` twice gives identical files; `acceptance.json` exists |
| M2 | COBOL wrappers for OpenBLAS and the glibc calls | [m2-cobol-wrappers](.kiro/specs/m2-cobol-wrappers/requirements.md) | `build/test-blas`, `build/test-platform` pass |
| M3 | Weight loader + numpy oracle + first matrix product | [m3-weight-loader-oracle](.kiro/specs/m3-weight-loader-oracle/requirements.md) | spot-check bit-exact; `layer.0.wq` projection within tolerance |
| M4 | Tokenizer (byte-level BPE) and chat template | [m4-tokenizer-chat-template](.kiro/specs/m4-tokenizer-chat-template/requirements.md) | id-for-id parity with HF; the acceptance prompt gives the 42 fixture ids |
| M5 | One transformer layer, then all 16, and the logits | [m5-forward-pass](.kiro/specs/m5-forward-pass/requirements.md) | every stage of layer 0 matches the oracle; final argmax is the fixture's first token |
| M6 | Generation loop, sampler, command line | [m6-generation-cli](.kiro/specs/m6-generation-cli/requirements.md) | greedy run prints the fixture answer; seeded sampling is deterministic |
| M7 | Performance: measure, then fix the compiler | [m7-performance](.kiro/specs/m7-performance/requirements.md) | a benchmark script and numbers in `docs/benchmarks.md` |
| M8 | Streaming output, green-screen TUI, launcher | [m8-streaming-tui](.kiro/specs/m8-streaming-tui/requirements.md) | tokens arrive incrementally; the TUI restores the terminal |
| M9 | Installer, lint, full suite, clean-clone check | [m9-install-release](.kiro/specs/m9-install-release/requirements.md) | `make test` green from a fresh clone |
| M10 | Docs catch up with the code (this milestone) | [m10-docs-refresh](.kiro/specs/m10-docs-refresh/requirements.md) | both benchmark rows re-measured; README rewritten; `make check-docs` and `make test` green |

Two milestones split into several specs as the work grew. M7 "measure" became a
measurement milestone and a compiler-patch one
([m7-native-float-compiler](.kiro/specs/m7-native-float-compiler/requirements.md));
M8's terminal UI grew into a full-screen app and two rounds of polish
([m8-full-screen](.kiro/specs/m8-full-screen/requirements.md),
[m8-ui-refinements](.kiro/specs/m8-ui-refinements/requirements.md),
[m8-ui-polish](.kiro/specs/m8-ui-polish/requirements.md)).

**Steering** ([.kiro/steering/](.kiro/steering/)) holds the standing rules the
agent reads every session:

- `product.md` — what COBOTRON is and the single acceptance test.
- `tech.md` — the runtime, and the COBOL-to-C calling conventions.
- `structure.md` — the repository layout and file-naming rules.
- `roadmap.md` — the milestone plan and gates.
- `workflow.md` — how tasks are gated, tested, and kept fast.
- `foreign-calls.md` — the whitelist of permitted C entry points.

**Hooks** ([.kiro/hooks/](.kiro/hooks/)) enforce the invariants automatically:

| Hook | Fires | Does |
| --- | --- | --- |
| [no-c-source.json](.kiro/hooks/no-c-source.json) | before a file write | blocks any write that would create or modify a `.c` or `.h` file |
| [cobc-syntax-on-save.json](.kiro/hooks/cobc-syntax-on-save.json) | saving a `.cob` file | runs `cobc -fsyntax-only` and reports errors |
| [ffi-audit-on-save.json](.kiro/hooks/ffi-audit-on-save.json) | saving a `.cob` file | runs the FFI audit that the foreign calls stay whitelisted |

Two things that shaped how it was built:

- **A numeric oracle, stage by stage.** Every stage of the COBOL forward pass
  was compared against a numpy reference ([tools/oracle.py](tools/oracle.py))
  before the next stage was written. M3 required the first matrix product to be
  bit-exact and the `layer.0.wq` projection within tolerance; M5 required every
  stage of layer 0 to match the oracle and the final-logit argmax to equal the
  fixture's first token.
- **Patching the compiler, not the model.** M7's measurement found that the
  stock compiler turns each `COMP-2` float operation into a GnuCOBOL
  `cob_decimal_*` decimal-runtime call (~0.7 microseconds each; see
  [docs/benchmarks.md](docs/benchmarks.md) and [docs/toolchain.md](docs/toolchain.md)).
  The next milestone patched `cobc` with an opt-in `-fnative-float` flag
  ([toolchain/native-float.patch](toolchain/native-float.patch)). The
  `test-native-*` targets prove the generated C is byte-for-byte identical with
  the flag off and that results agree within tolerance with it on.

## How it works

```
prompt
  │  chat template + byte-level BPE           cobol/tokenizer-*.cob
  ▼
token ids ─► embedding lookup                 cobol/forward.cob
  │
  ▼
16 × transformer layer                        cobol/rmsnorm.cob, cobol/rope.cob,
  RMSNorm → RoPE → attention + KV cache        cobol/attention.cob, cobol/kv-cache.cob,
          → SwiGLU feed-forward                cobol/ffn.cob
  │
  ▼
final RMSNorm ─► logits                       cobol/forward.cob
  │
  ▼
greedy sampler ─► detokenize ─► stream token   cobol/sampler.cob, cobol/streamer.cob
```

Each emitted id is appended to the sequence and drives the next step until a
stop id is produced.

## The no-C rule

The runtime writes no C. The only C it calls is OpenBLAS (the weight-matrix
products) and glibc (a few OS calls: mmap, clock, flush, terminal control), and
those foreign calls live in exactly two files:
[cobol/blas.cob](cobol/blas.cob) and [cobol/platform.cob](cobol/platform.cob).
The whitelist is enforced on every COBOL save by
[tests/python/test_ffi_audit.py](tests/python/test_ffi_audit.py). The only C
anywhere in the repository is the GnuCOBOL compiler patch under `toolchain/` —
a build tool, not part of the runtime.

## The compiler flag

Stock GnuCOBOL compiles every `COMP-1`/`COMP-2` arithmetic operation into
`cob_decimal_*` GMP decimal-runtime calls, which is ruinously slow for per-token
float math. The compiler patch adds an opt-in `cobc -fnative-float` flag that
lowers pure float arithmetic and the transcendental intrinsics to inline
IEEE-754 math and libm calls instead. See
[toolchain/native-float.README.md](toolchain/native-float.README.md) for what it
changes and [docs/benchmarks.md](docs/benchmarks.md) for the measured cost. The
patch is why the runtime is usable at all.

## Correctness and testing

Correctness is numeric. The build is held to float32 `transformers` token for
token on the acceptance prompt, and every stage of the COBOL forward pass is
checked against the numpy oracle within a written tolerance. The native-float
results are proven under both the stock and the patched compiler, and corrupted
model files are refused. `make test` is the suite entry point; see
[docs/testing.md](docs/testing.md) for the layout and how to run a single test.

## Quick start

Prerequisites:

- A Linux machine (x86-64, developed on Ubuntu 24.04).
- About 5 GB of free disk for the float32 weights (~4.9 GB).
- A Hugging Face token is **optional**. The weights are fetched from the ungated
  mirror `unsloth/Llama-3.2-1B-Instruct` by default; a token in `HF_TOKEN` or a
  `.hf_token` file only adds the gated `meta-llama` source as the first choice.
- Time: the toolchain build and the weight/tokenizer conversion are slow,
  one-time steps. See [docs/toolchain.md](docs/toolchain.md).

Install from the repository root. The installer runs the existing make targets
in order (`make bootstrap`, `make download`, `make convert`, `make build/cobotron`),
stopping on the first failure:

```sh
./install.sh
```

Then launch the terminal interface:

```sh
scripts/cobotron-tui.sh
```

Or ask a single question without the TUI:

```sh
build/cobotron --prompt "What is the capital of Poland?" --no-tui
```

`Ctrl-C` quits at any time; the launcher restores the terminal on the way out.

## Performance

Measured on 2026-12-03, on a 13th Gen Intel Core i5-1335U, patched build versus
stock GnuCOBOL. The full report, environment, and exact commands are in
[docs/benchmarks.md](docs/benchmarks.md).

Short prompt ("What is the capital of Poland?", 42 prompt tokens, 7 emitted):

| Build | Threads | Decode (tok/s) | Time to first token (s) |
| --- | --- | --- | --- |
| stock | 12 | 0.0342 | 867 |
| stock | 1 | 0.0414 | 729 |
| patched | 12 | 3.41 | 11.1 |
| patched | 1 | 3.79 | 11.0 |

The launcher sets `OPENBLAS_NUM_THREADS=$(nproc)` (12 threads on this CPU), so
the headline is the 12-thread row: the patched build decodes at 3.41 tok/s
against the stock build's 0.0342 tok/s, a **99.5x** decode speedup, both rows
measured the same way on the same host.

Long prompt (161 prompt tokens, 8 emitted, 8 threads):

| Build | Threads | Decode (tok/s) | Method |
| --- | --- | --- | --- |
| patched | 8 | 3.18 | external stream (wall clock) |
| stock | 8 | 0.01 | internal timers (older, not re-measured) |

Here the patched build decodes at 3.18 tok/s against a stock figure of
0.01 tok/s, **at least 212x**. This one is a lower bound, not a like-for-like
result: the stock figure is the older measurement shown to two decimals, so its
true value is below 0.015, and it used a different timing method and was not
re-measured (a single stock long-prompt run takes hours).

## Limitations

- A 1B-parameter model. It often returns wrong or weak answers; COBOTRON is a
  demonstration of running the math in COBOL, not a capable assistant.
- CPU-only. There is no GPU path.
- Linux-only (x86-64).
- The model weights are not bundled; they are downloaded on install.
- Usable only with the patched compiler; the stock build is too slow to be
  practical.
- On this CPU a single thread is slightly faster than twelve (3.79 vs
  3.41 tok/s), yet the launcher uses `$(nproc)`.
- The block-character logo has a fixed width wider than an 80-column screen, so
  the TUI needs a wide terminal or the logo wraps.

## License

The COBOTRON project is distributed under the MIT License (see
[LICENSE](LICENSE)). The `-fnative-float` GnuCOBOL compiler patch is a
derivative of GnuCOBOL and is distributed under GPL-3.0 (see
[toolchain/native-float.README.md](toolchain/native-float.README.md)). The model
weights are governed by Meta's Llama 3.2 Community License.
