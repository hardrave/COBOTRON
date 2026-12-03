---
inclusion: always
---

# Roadmap

One spec per milestone, written when get there. Each row has a gate: a command that has to pass before I start the next one. Details live in the specs, this is just the plan.

| # | Milestone | Gate |
| --- | --- | --- |
| M1 | Toolchain, model download, conversion to my own binary formats, acceptance fixture from transformers | `make convert` twice gives identical files; `tests/fixtures/acceptance.json` exists |
| M2 | COBOL wrappers for OpenBLAS and the few glibc calls (mmap, clock, flush, tty), with tests | `build/test-blas`, `build/test-platform` pass |
| M3 | Weight loader in COBOL that validates the file and hands out tensor pointers; numpy reference ("oracle") that reads the same file; first real matrix product compared to numpy | spot-check bit-exact; `layer.0.wq` projection within tolerance |
| M4 | Tokenizer in COBOL (UTF-8, pretokenizer, byte-level BPE, detokenizer) plus the chat template | id-for-id parity with Hugging Face `tokenizers` on fixtures and a random sweep; the acceptance prompt gives the 42 ids in the fixture |
| M5 | One transformer layer in COBOL (RMSNorm, RoPE, attention with KV cache, SwiGLU), then all 16 and the logits | every stage of layer 0 matches the oracle; argmax of the final logits is the fixture's first token |
| M6 | Generation loop, sampler, command line | greedy run prints the fixture answer with the exact ids; seeded sampling is deterministic |
| M7 | Performance. Measure first; expect the stock compiler to be very slow on float math and decide what to do about it | a benchmark script and numbers in `docs/benchmarks.md` |
| M8 | Streaming output, green-screen TUI, launcher script | tokens arrive incrementally; TUI restores the terminal |
| M9 | Installer, lint, full test suite, clean-clone check, docs | `make test` green from a fresh clone |

Open questions I expect to answer along the way: how slow is COBOL float arithmetic really (M7); how to hold a 4.9 GB weight file when COBOL data items have size limits (M3: mmap and pointers, probably); how to do the tokenizer's Unicode-aware regex without a regex engine (M4: class tables baked into the vocabulary file).


## M7 split: measured, now the compiler (decided 2026-11-20)

M7a is done. The benchmark (docs/benchmarks.md, spikes/NOTES.md) answered the
open question: COBOL float is slow because cobc turns every COMPUTE on COMP-2
into cob_decimal_* GMP decimal calls, about 0.7 us per op. OpenBLAS is not the
problem, more threads make it slower not faster.

So M7 becomes two. M7a was measure. M7b is the fix.

The fix has to be in the compiler. Rewriting the hot loops in C is off the
table, the steering says no project C. GnuCOBOL is GPL and it compiles COBOL
to C, so I can patch it. The plan: an opt-in flag so that when a COMPUTE (and
simple MOVE / ADD / SUBTRACT / MULTIPLY / DIVIDE and compares) has only
COMP-1/COMP-2 operands, cobc emits plain C double math instead of the decimal
calls. Everything else stays on the normal path, and with the flag off the
generated C must be byte for byte the same. A contained change in one or two
compiler files.

M7b is its own spec (m7-native-float-compiler), written when I get there.

## M8 split: shipped the TUI, now the full-screen app (decided 2026-11-24)

M8a is done. Streaming, the green scrolling TUI, the launcher (spec
m8-streaming-tui). It works but it scrolls like a plain log. I want it to look
like a real app.

So M8 becomes two. M8a was the streaming TUI. M8b is the full screen version:
the logo pinned and centered at the top the whole time, a live prefill/decode
tok/s panel under it, the conversation in a scroll region below. Pure COBOL and
ANSI escapes, no ncurses, no new foreign calls, built on the M8a Output_Router /
Streamer / TUI. Terminal always restored on exit or a kill.

M8b is its own spec (m8-full-screen), written when I get there. The installer
stays M9.


## M8c: UI refinements after living with it (decided 2026-11-25)

M8a and M8b are done and the full-screen app works (specs m8-streaming-tui and
m8-full-screen). After running it for a while I have a pile of small UI things I
want different, so one more round. This is not a split of the old M8 scope, just
follow-up polish I only saw once it was in front of me.

The gist: cut the clutter (drop the per-step load lines; after an answer show
nothing but the answer, no status line / rule / diagnostic dump), a new
block-character logo with the title and model name back under it, USER: and
COBOTRON: both with the label on its own line and the text below, ctrl+c stops
generation and quits, a green block cursor to match the theme, and fix the
launcher (it never passes the model paths, so it only works from the repo root).
The diagnostic stats go for good; only --trace-ids stays, the tests need it.

Still no new foreign calls: ctrl+c is an stty change (the launcher trap already
restores the terminal), the cursor colour is one more ANSI escape through the
Output_Router. The one thing it reverses on purpose is the M8a/M8b "no mid-answer
interrupt" line - now ctrl+c is that interrupt (quit only; back-to-prompt would
need a new libc call I am not adding).

M8c is its own spec (m8-ui-refinements), written when I get there. The installer
stays M9.

## M8d: more UI tweaks after M8c (decided 2026-11-25)

M8c shipped and I kept tweaking - a few more small things, same deal as before,
follow-up polish and not a split of old scope.

The gist: a new, bigger block logo (the tall ASCII one, 8 rows), one blank line
between the logo and the title, one blank line after the prefill/decode panel and
the rule, and one blank line after each prompt and each answer so it breathes.
And the user's typed prompt goes dim like the answer - only the USER: and
COBOTRON: labels stay bright.

The new logo is wide, about 109 columns, so it needs a wide terminal or it wraps;
it does not fit an 80-column screen and I am fine with that. Still no new foreign
calls, nothing reversed except the M8c "only the needed line breaks" line. M8d is
its own spec (m8-ui-polish). Installer stays M9.

## M10: docs catch up with the code (decided 2026-12-03)

M9 is done, the engine is frozen. docs/benchmarks.md still has only the stock
compiler numbers from before the M7b patch, and the README is weak.

So one more milestone, docs only: benchmark again on the patched build (same
prompt, same threads), both rows in docs/benchmarks.md, then a README rewrite.
No changes in cobol/, toolchain/ or the fixtures, and every number comes from
a run on this machine.

M10 is its own spec (m10-docs-refresh).