# COBOTRON command line

`build/cobotron` is the runtime. It parses the flags below, applies the
defaults, validates the arguments, and (from M6 task 4.2 on) loads the model
and streams the answer. This document is the authoritative list of flags; the
`--help` output mirrors it.

```
cobotron --prompt TEXT [options]
```

Flags may appear in any order. A flag given more than once takes the value or
switch state of its **last** occurrence.

## Flags

| Flag | Value | Default | Purpose |
| --- | --- | --- | --- |
| `--prompt` | text | (required) | The user question to answer. Required unless `--help` or `--version` is given. |
| `--system` | text | built-in Llama system prompt | Custom system message. When absent, the default Llama system block is used. |
| `--weights` | path | `models/cobotron/weights.bin` | The converted float32 weight file. |
| `--tokenizer` | path | `models/cobotron/tokenizer.bin` | The converted tokenizer file. |
| `--max-tokens` | integer >= 1 | `1800` | Maximum number of tokens to generate. |
| `--context` | integer 1..2048 | `2048` | Maximum total sequence length (prompt ids + generated ids). May not exceed 2048. |
| `--greedy` | switch | on (default mode) | Greedy decoding: pick the largest-logit token, smallest id on a tie. This is the default sampling mode. |
| `--temperature` | decimal > 0 | `1.0` (mode off) | Sample with this temperature; **presence** of this flag switches sampling on. |
| `--top-k` | integer >= 0 | `0` (no limit) | Keep only the N highest-probability tokens before drawing. `0` means no count limit. Requires `--temperature`. |
| `--top-p` | decimal 0 < p <= 1 | `1.0` (no truncation) | Nucleus threshold: keep the smallest leading set of tokens whose probabilities reach this cumulative mass. Requires `--temperature`. |
| `--seed` | integer >= 0 | `42` | Seed for the sampling PRNG; the same seed reproduces the same sampled text. |
| `--trace-ids` | switch | off | Print each emitted token id, in order, to stderr. |
| `--no-tui` | switch | off | Force plain-text streaming (no terminal UI) even when stdout is a terminal. |
| `--theme` | `green` \| `amber` \| `white` | `green` | Phosphor colour palette for the terminal UI. An invalid value is a usage error (exit 2) naming `--theme`. |
| `--no-color` | switch | off | Disable all colour and styling; output is plain text with no ANSI escape sequence. |
| `--version` | switch | — | Print the program and version, then exit 0 (loads nothing). |
| `--help` | switch | — | Print this flag list, then exit 0 (loads nothing). `--help` wins over `--version`. |

## Sampling mode

The sampling mode is **greedy** unless `--temperature` is present, in which case
it is **temperature sampling**. `--top-k` and `--top-p` refine temperature
sampling and therefore require `--temperature`; `--greedy` may not be combined
with any of `--temperature`, `--top-k`, or `--top-p`.

## Streaming output

Once the model is loaded and the prompt is built, the Generator prefills the
prompt and then decodes answer tokens one at a time, streaming each as it is
produced (from M6 task 4.3 on).

- **Standard output is exactly the answer.** For every emitted token the
  Generator writes the UTF-8 bytes the tokenizer decoder produces for that id,
  with no separator and no trailing newline, and flushes them so they appear
  before the next (slow) forward pass runs. The complete standard-output byte
  stream therefore equals the decoder output for the full ordered list of
  emitted token ids — nothing else is ever written to standard output.
- **Everything else goes to standard error.** Diagnostics, the traced token ids
  (`--trace-ids`, one base-ten id per line), and the phase timing and counts
  are written only to standard error, so a pipe reading standard output
  receives only the answer text.
- **Counts and timing.** On a normal finish the Generator writes four lines to
  standard error, each with distinguishing text so it is never mistaken for a
  bare trace-id line: `cobotron: prompt ids: N`, `cobotron: emitted ids: N`,
  `cobotron: prefill seconds: S`, and `cobotron: decode seconds: S`. The two
  durations are the monotonic-clock wall time of the prefill phase and of the
  decode loop, in seconds.
- **Plain text in Plain_Mode.** In Plain_Mode the stream is plain text with no
  terminal control sequences. Plain_Mode is selected when stdout is not a
  terminal, when `--no-tui` is given, or (for colour) when `--no-color` is
  given; the green-screen terminal UI (and the `--theme` palette) is the M8
  terminal-UI behaviour selected only when stdout is a terminal.

## When generation stops

The decode loop ends before sampling the next token on the first of these to
hold, and the stop token itself is never emitted:

- a sampled id is a stop id (`128001`, `128008`, or `128009`);
- the emitted-token count reaches `--max-tokens`;
- the next token would need a sequence position equal to `--context` (the
  context limit), i.e. prompt ids + emitted ids has reached the limit.

All three end the run with exit code `0`.

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | The run finished normally, or `--help`/`--version` printed. |
| `2` | A usage error: an unknown flag, a value flag with no value, a non-numeric or out-of-range value, a conflicting combination, or none of `--prompt`/`--help`/`--version`. The usage message on stderr names the offending flag or the missing requirement. |
| `1` | Valid arguments but the run could not complete (model load failure, a prompt that does not fit the context, or a logit vector with no selectable token). Added from task 4.2 on. |

Validation always runs before any model load, so a mistyped command (`2`) is
never confused with a model failure (`1`), and never pays the load cost.

## Environment variables

| Variable | Read by | Purpose |
| --- | --- | --- |
| `OPENBLAS_NUM_THREADS` | OpenBLAS | Number of BLAS threads. The Launcher sets it from `nproc`. |
| `COBOTRON_LOG` | Launcher | Where the Launcher sends the binary's standard error (the Diagnostic_Stats). When set, the Launcher redirects standard error to this file; when unset, it is discarded to `/dev/null` so the stats stay off the green screen. Set it (for example `COBOTRON_LOG=run.log scripts/cobotron-tui.sh`) to capture the prompt/emitted counts and phase timings while running the TUI. |

The Launcher (`scripts/cobotron-tui.sh`) runs the binary as a waited-on child
and keeps its standard error off the terminal by directing it to `COBOTRON_LOG`
(or `/dev/null`). Running the binary directly instead leaves its standard-error
diagnostics going wherever the invoking shell's standard error points.

## Stopping the TUI

There is no mid-answer keyboard interrupt. While an answer streams the terminal
is in raw mode, which clears the signal-generating characters (ISIG), so
`Ctrl-C` is read as ordinary input and discarded rather than interrupting
generation. The supported ways to stop are to type an Exit_Command (`exit` or
`/exit`) at the query prompt between answers, or to kill the process through the
Launcher, whose exit trap restores the terminal. See `docs/tui.md`.
