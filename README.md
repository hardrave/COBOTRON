# COBOTRON

COBOTRON is a local inference runtime for Llama 3.2 1B Instruct written in
GnuCOBOL. You type a question in a terminal, a 1.2B-parameter model answers, and
the math that produced the answer ran in COBOL.

The only C the runtime uses is OpenBLAS and glibc, called straight from COBOL for
the weight-matrix products and a handful of OS calls. Those foreign calls live in
exactly two files: `cobol/blas.cob` (OpenBLAS) and `cobol/platform.cob` (glibc).
Nothing else in the runtime leaves COBOL.

## Requirements

- Target platform: Ubuntu 24.04.
- Required packages: `gnucobol3`, `libopenblas-dev`, `python3.12`,
  `python3.12-venv`, `gcc`, `make`.
- A wide terminal is recommended (see [Known limits](#known-limits)).

## Install

Run the installer from the repository root:

```sh
./install.sh
```

It orchestrates `make bootstrap`, `make download`, `make convert`, and
`make build/cobotron` in that order, announcing each step and stopping on the
first failure.

## Model download

The default download path uses `make download` against the ungated
`unsloth/Llama-3.2-1B-Instruct` mirror. It needs no Hugging Face license
acceptance and no token.

### Optional token

An optional Hugging Face token can be supplied through the `HF_TOKEN` environment
variable or a `.hf_token` file at the repository root. It is used only for a gated
primary source, if one is ever added to `checkpoint-lock.json`, and is not needed
for the default path.

### Manual download fallback

When `make download` cannot reach the network, place the six checkpoint files by
hand into `models/Llama-3.2-1B-Instruct/`:

- `config.json`
- `generation_config.json`
- `model.safetensors`
- `tokenizer.json`
- `tokenizer_config.json`
- `special_tokens_map.json`

Then re-run `make download` or `make convert` so the SHA-256 check against the
lock still runs.

## Convert and build

Convert the model with:

```sh
make convert
```

Build the runtime with:

```sh
make build/cobotron
```

## Run

Run the terminal interface with:

```sh
scripts/cobotron-tui.sh
```

## Known limits

- The eight-row block logo is about 109 columns wide. On a terminal narrower than
  that, including an 80-column screen, it wraps or does not fit, so a wide terminal
  is recommended.
- COBOL float arithmetic is slow. See `docs/benchmarks.md` for the measured
  numbers.

## Development

`make test` runs the M1–M5 suites, and `make lint` (`ruff check` plus
`ruff format --check` over `tools/` and `tests/python/`) runs as part of the M1
suite.

## License

COBOTRON is distributed under the MIT License, as stated in the repository
`LICENSE` file.
