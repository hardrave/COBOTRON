---
inclusion: always
---

# Tech

## Runtime

- GnuCOBOL 3.x, free-format source (`cobc -free`). Ubuntu 24.04 ships 3.1.2 as `gnucobol3`.
- OpenBLAS (`libopenblas-dev`) for the weight-matrix products. The intent is to CALL it straight from COBOL. Whether that works, and how arguments have to be passed, is the first thing to find out (a spike before M1); the answer goes into this file and into `spikes/NOTES.md`.
- The runtime will also need a few OS calls (mapping the weight file read-only, a monotonic clock, flushing stdout, later terminal control). Same intent: call glibc directly from COBOL. Same spike.
- No C source in this repository. If a task looks like it needs C, stop and say so instead of writing it.

## Offline tooling

- Python 3.12 in `.venv` (`make venv`): `torch==2.6.0` (CPU wheel), `transformers==4.48.3`, `safetensors`, `numpy`, `tokenizers`. Pin these; the reference numbers depend on them.
- Used only for: downloading the checkpoint, inspecting `config.json`, converting weights and the tokenizer into our own binary files, generating reference tensors and fixtures, and the test harness. Never at inference time.

## Model

Llama 3.2 1B Instruct from Hugging Face (`meta-llama/Llama-3.2-1B-Instruct`; `unsloth/Llama-3.2-1B-Instruct` is an ungated mirror with the same weights). Architecture constants, to be confirmed against `config.json` in M1 and then treated as fixed: hidden 2048, 16 layers, 32 heads, 8 KV heads, head_dim 64, intermediate 8192, vocab 128256, RMSNorm eps 1e-5, RoPE theta 500000 with Llama 3 scaling, tied input/output embeddings. Special tokens: `<|begin_of_text|>` 128000, `<|end_of_text|>` 128001, `<|start_header_id|>` 128006, `<|end_header_id|>` 128007, `<|eot_id|>` 128009.

Model files live under `models/` (git-ignored): the downloaded checkpoint and the converted files COBOL reads. The layout of those files is decided in M1 and documented under `docs/`.

## Build and run

`make` is the entry point. Targets appear as the roadmap progresses; `make help` lists them. Tests are shell scripts and small COBOL/Python programs under `tests/`, run by `make test`. Threads for OpenBLAS come from `OPENBLAS_NUM_THREADS`.
