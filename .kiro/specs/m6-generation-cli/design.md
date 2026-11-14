# Design Document

## Overview

M6 turns the single-token forward pass proven in M5 into a running program. It
composes the existing M2–M5 components and adds the pieces that drive them: a
**Sampler** that turns a logit vector into one token id, a **Generator** that
prefills the prompt and decodes answer tokens in a loop, and a **CLI** that
parses flags, loads the model files, builds the chat prompt, and streams the
answer. The M5 placeholder `cobol/cobotron.cob` is replaced by the real CLI +
Generator; everything numeric still runs in COBOL (OpenBLAS only for the
weight-matrix products, glibc only through the platform wrapper).

Scope of new and changed code:

- **New** `cobol/sampler.cob` (program-id `SAMPLER`, prefix `SM-`): greedy and
  temperature sampling of a `Logit_Vector`, callable standalone.
- **New** `cobol/copy/sampler.cpy`: caller-side argument records for `SAMPLER`.
- **Rewritten** `cobol/cobotron.cob` (program-id `COBOTRON`, prefix `CB-`): the
  CLI front end and the Generator loop.
- **One additive tokenizer entry** `TK-CHAT-SYS` in the existing
  `cobol/tokenizer-chat.cob` (program `TOKENIZER-CHAT`) plus two additive
  LINKAGE records in `cobol/copy/tokenizer.cpy`. This is the **only** change to
  M4: `TK-CHAT` and every M4 tokenizer fixture and test stay byte-identical.
  The chat framing (special tokens, header structure, the "\n\n" wrapping of
  the system block) is refactored so it lives in **one** shared assembly path
  used by both `TK-CHAT` and `TK-CHAT-SYS`; only the system message body
  differs between them, and that body is encoded through the already-tested
  `TK-ENCODE`. This mirrors the additive header-scalars accessor M5 added to the
  M3 loader without changing existing behavior.
- **New tests**: `tests/cobol/test-sampler.cob` (the COBOL Sampler unit test),
  `tests/cobol/sampler-harness.cob` (a thin probe the Python property tests
  drive on constructed logits), `tests/cobol/test-chat-sys.cob` (the additive
  TK-CHAT-SYS parity test), the `tests/python/test_sampler_*.py` property
  drivers, and `tests/integration/m6-gate.sh` (the end-to-end gate).
- **Makefile**: the `build/cobotron` runtime link (now also linking the sampler
  and the four tokenizer programs), `build/test-sampler`, `build/sampler-harness`,
  `build/test-chat-sys`, and the `test-sampler`, `test-chat-sys`, and `test-m6`
  targets, with real dependencies so only changed COBOL recompiles.

The acceptance contract is unchanged from the roadmap: `build/cobotron --prompt
"What is the capital of Poland?"` run greedily must emit the exact fixture ids
`[791, 6864, 315, 28702, 374, 73276, 13]` and stream "The capital of Poland is
Warsaw.", and a seeded temperature run must be byte-for-byte reproducible.

### How the existing components are reused (not redesigned)

| Component | Program / entry | M6 use |
| --- | --- | --- |
| Weight_Loader | `WEIGHT-LOADER` / `WL-LOAD`, `WL-UNMAP` | map/validate `weights.bin` at the `--weights` path |
| RoPE_Init | `ROPE-INIT` / `RP-INIT` | build the rotary tables once after the weight load |
| Forward_Pass | `FORWARD` / `FW-TOKEN` | one call per position: token id + 0-based position → 128256 logits |
| KV_Cache | `KV-CACHE` / `KV-RESET` | reset once before the prefill of each sequence |
| Tokenizer_Init | `TOKENIZER-INIT` / `TK-LOAD`, `TK-UNLOAD` | map/validate `tokenizer.bin` at the `--tokenizer` path |
| Chat_Template | `TOKENIZER-CHAT` / `TK-CHAT`, **`TK-CHAT-SYS`** | build the prompt ids (default or custom system message) |
| Tokenizer_Decoder | `TOKENIZER-DECODE` / `TK-DECODE` | decode each emitted id to UTF-8 bytes for streaming |
| Platform_Wrapper | `PLATFORM` / `PF-CLOCK`, `PF-FLUSH`, `PF-IS-TTY` | phase timing, per-token flush, tty probe |

## Architecture

`COBOTRON` is the single `-x` main of the run unit. It owns two logical parts in
one program — the **CLI** (argument parsing, validation, model loading, prompt
building) and the **Generator** (prefill then decode) — and reaches every other
capability by `CALL`ing a separately compiled program's entry. No new path to a
C library is added: the sampler is pure COBOL, and the only glibc/OpenBLAS calls
remain inside `platform.cob` and `blas.cob`, exactly as the FFI audit requires.

```mermaid
flowchart TD
    argv[["argv (ACCEPT FROM ARGUMENT-VALUE)"]] --> CLI
    subgraph COBOTRON [COBOTRON run-unit main]
        CLI["CLI: parse flags, defaults,\nvalidate, --help/--version"]
        GEN["Generator: Prefill_Phase\nthen Decode_Phase"]
    end
    CLI -->|usage err| EX2([exit 2])
    CLI -->|help/version| EX0([exit 0])
    CLI -->|TK-LOAD / WL-LOAD / RP-INIT| LOAD{load ok?}
    LOAD -->|no| EX1([exit 1])
    LOAD -->|yes| PROMPT
    PROMPT["build prompt:\nTK-CHAT (no --system)\nor TK-CHAT-SYS (--system)"] --> GEN
    GEN -->|KV-RESET once| KV[(KV_Cache)]
    GEN -->|FW-TOKEN id,pos| FW[FORWARD]
    FW -->|128256 logits| GEN
    GEN -->|SM-SEED / SM-SAMPLE| SM[SAMPLER]
    SM -->|token id or 'no selectable'| GEN
    GEN -->|TK-DECODE emitted id| DEC[TOKENIZER-DECODE]
    DEC -->|UTF-8 bytes| OUT[["stdout (DISPLAY) + PF-FLUSH"]]
    GEN -->|PF-CLOCK x4, PF-FLUSH| PF[PLATFORM]
    GEN -->|trace ids / counts / timing| ERR[["stderr (UPON SYSERR)"]]
    FW -.BL-GEMV.-> BLAS[BLAS → OpenBLAS]
    FW -.weight ptrs.-> WL[WEIGHT-LOADER]
```

### Control flow at the top level

1. **Parse** argv into the `CB-CONFIG` record (any order, last occurrence wins).
2. If `--help`/`--version`: print and `STOP RUN` with code 0, loading nothing.
3. **Validate**: on any bad argument, write usage naming the offending flag to
   stderr and `STOP RUN` with code 2.
4. **Load**: `TK-LOAD`, then `WL-LOAD`, then `RP-INIT`; any failure → a
   diagnostic naming the failed step on stderr and `STOP RUN` with code 1.
5. **Build prompt**: `TK-CHAT` when `--system` is absent, else `TK-CHAT-SYS`
   with the `--system` text; a chat failure or a prompt that does not fit the
   context → stderr diagnostic and code 1.
6. **Generate**: `KV-RESET`; Prefill_Phase; Decode_Phase; stream text to stdout,
   trace/counts/timing to stderr; `STOP RUN` with code 0.

### Data-flow across one generated token (Decode_Phase)

Starting from the current logit vector (the prefill's final-position logits for
the first token), each decode step does exactly: `SM-SAMPLE` → (stop test) →
emit (`TK-DECODE` + write + `PF-FLUSH`) → `FW-TOKEN(sampled id, next position)`
→ new current logit vector. One sampler draw per emitted token; no logit vector
is sampled twice.

## Components and Interfaces

Every inter-program call uses ordinary COBOL `CALL ... USING ... BY REFERENCE`
(the default) and reads `RETURN-CODE` for the Result_Code, exactly as the M3–M5
callers do. `SAMPLER` is pure COBOL, so no FFI rules apply to it; the FFI rules
below matter only for the PRNG arithmetic (which uses `BINARY-DOUBLE UNSIGNED`)
and for the glibc calls that stay inside `PLATFORM`.

A caller must own real `WORKING-STORAGE` records to pass `BY REFERENCE`, while a
callee's `ENTRY ... USING` parameters are `LINKAGE SECTION` records laid over
those bytes (COBOL matches arguments by position, not name). So each new
copybook, like the M3/M4 ones, is the runtime program's copybook, and callers
(the Generator, the test drivers) mirror the record layouts they need.

### Sampler (`cobol/sampler.cob`, program-id `SAMPLER`, prefix `SM-`)

`SAMPLER` is **not** declared `INITIAL`, so GnuCOBOL keeps its `WORKING-STORAGE`
between calls — that persistence holds the PRNG state across the one draw per
emitted token (the same reason `KV-CACHE` and `PLATFORM` are non-`INITIAL`).
One unused primary entry (`MAIN-ENTRY`, returns 0) plus two secondary entries,
each ending in `GOBACK` with the helper paragraphs after all entries.

#### `SM-SEED` — initialize the PRNG from the seed

`CALL "SM-SEED" USING SM-SEED-VALUE`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `SM-SEED-VALUE` | `BINARY-LONG` | in | the `--seed` value (0 … 2^31−1), validated ≥ 0 by the CLI |

Sets the 64-bit PRNG state `SM-PRNG-STATE` (a `BINARY-DOUBLE UNSIGNED`) from the
seed. Returns `RETURN-CODE` 0. The Generator calls `SM-SEED` once, before the
Decode_Phase, so the draw for the Nth emitted token depends only on the seed and
N (R9.1, R9.4). Greedy runs never call `SM-SEED` and never advance the PRNG
(R7.3).

#### `SM-SAMPLE` — select one token id from a logit vector

`CALL "SM-SAMPLE" USING SM-LOGITS SM-PARAMS SM-RESULT`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `SM-LOGITS` | `COMP-1 OCCURS 128256` group | in | the `Logit_Vector` to sample from |
| 2 | `SM-PARAMS` | group (below) | in | mode and sampling parameters |
| 3 | `SM-RESULT` | group (below) | out | the selected token id |

`SM-PARAMS` and `SM-RESULT`:

```cobol
01  SM-PARAMS.
    05  SM-MODE     BINARY-LONG.   *> 0 = Greedy_Sampling, 1 = Temperature_Sampling
    05  SM-TEMP     COMP-2.        *> Temperature (> 0); read only when SM-MODE = 1
    05  SM-TOP-K    BINARY-LONG.   *> Top_K (0 = no count limit)
    05  SM-TOP-P    COMP-2.        *> Top_P (0 < p <= 1; 1.0 = no nucleus cut)
01  SM-RESULT.
    05  SM-RESULT-ID  BINARY-LONG. *> selected token id, 0..128255 (set only on success)
```

Result_Code contract (the project convention, 0 success / −1 failure):

- `RETURN-CODE = 0`: a token was selected; its id is in `SM-RESULT-ID`.
- `RETURN-CODE = -1`: **no selectable token** (R10.1, R10.3). `SM-RESULT-ID`
  is left untouched. The Candidate_Window constant (30.0) is a `78`-level
  literal inside `SAMPLER`, not a parameter.

`SM-SAMPLE` holds its candidate scratch in `WORKING-STORAGE` (see Data Models);
no 128256-wide buffer is passed by the caller beyond `SM-LOGITS`.

Caller-side copybook `cobol/copy/sampler.cpy` supplies `SM-SEED-VALUE`,
`SM-PARAMS`, `SM-RESULT` as `WORKING-STORAGE` record descriptions (no `CALL`s),
so a caller `COPY`s it and passes `FW-LOGITS` (from `forward.cpy`) as
`SM-LOGITS`. `SAMPLER` itself declares the matching `LINKAGE` records plus its
private `SM-PRNG-STATE` and candidate tables.

### Generator (inside `cobol/cobotron.cob`, prefix `CB-`)

The Generator is not a separate program; it is the body of `COBOTRON` after a
successful load. It drives the existing entries. Its own records come from
`COPY "forward.cpy"` (for `FW-TOKEN`, `KV-RESET` arguments), `COPY
"sampler.cpy"`, and `COPY "tokenizer.cpy"`-mirrored `WORKING-STORAGE` (the
Generator mirrors the `TK-*` layouts it needs, the same split `tok-cli` uses).

Prefill_Phase (R5):

1. `CALL "KV-RESET"` once (R5.1).
2. For `i = 0 … P−1` (P = prompt id count), `CALL "FW-TOKEN" USING
   CB-PROMPT-ID(i+1) CB-POS CB-LOGITS` with `CB-POS = i` (R5.2); no sampling
   (R5.3).
3. Keep `CB-LOGITS` from `i = P−1` as the first current logit vector (R5.4).

Decode_Phase (R6), one iteration per candidate token, `CB-EMITTED` counting
emitted ids:

1. If `CB-EMITTED = Max_Tokens` → end (R6.3). If `P + CB-EMITTED ≥
   Context_Limit` → end before sampling (R6.4).
2. `CALL "SM-SAMPLE" USING CB-LOGITS SM-PARAMS SM-RESULT`; `RETURN-CODE = -1`
   → stderr diagnostic, `STOP RUN` code 1 (R10.2).
3. If `SM-RESULT-ID` ∈ Stop_Ids `{128001, 128008, 128009}` → end, do **not**
   emit (R6.2).
4. Emit: `CALL "TK-DECODE"` on the single id, write the decoded bytes to stdout,
   `CALL "PF-FLUSH"` (R11.1, R11.2); if `--trace-ids`, write the id as a base-ten
   line to stderr (R11.3). `ADD 1 TO CB-EMITTED`.
5. `CALL "FW-TOKEN" USING SM-RESULT-ID CB-POS CB-LOGITS` with `CB-POS = P +
   CB-EMITTED − 1` → the next current logit vector (R6.1, R6.6, R6.7).

The first generated token is placed at position P (R5.5): on the first decode
step `CB-EMITTED` is 1 when the forward runs, so `CB-POS = P + 1 − 1 = P`. In
general the forward that processes the k-th generated token uses position
`P + k − 1`, equivalently the prompt count plus the number of tokens emitted in
earlier decode steps (R6.6).

Timing (R12): `CALL "PF-CLOCK" USING CB-T0` before and `CB-T1` after the
Prefill_Phase, and `CB-T2`/`CB-T3` around the Decode_Phase; on finish, write to
stderr the prompt id count, the emitted id count, and the two durations in
seconds (`CB-T1 − CB-T0`, `CB-T3 − CB-T2`).

### Additive chat entry `TK-CHAT-SYS` (`cobol/tokenizer-chat.cob`)

`TK-CHAT-SYS` is added beside the existing `TK-CHAT`, reusing the **exact** same
framing. The current `TK-CHAT` body is refactored so the assembly of BOS + the
system block + the user block + the assistant opening lives in one shared
paragraph (`CH-ASSEMBLE`), parameterized only by the system **message text** in
a shared buffer. `TK-CHAT` fills that buffer with the pinned default date block;
`TK-CHAT-SYS` fills it with the caller's text. Everything else — the
`<|begin_of_text|>` id, the `<|start_header_id|>`/role/`<|end_header_id|>`
headers, the leading `"\n\n"` and trailing `"\n\n"` of the system block, the
`<|eot_id|>` placement, the user block (`"\n\n"` + question + `<|eot_id|>`), the
assistant opening (`"\n\n"`), the Context_Budget and output-capacity checks, and
the id copy-out — is shared verbatim. The system body text (default or custom)
is routed through `TK-ENCODE`, so a special-token literal in the text becomes
regular ids, never a special id, exactly as `TK-CHAT` already does.

Definition of the swapped body (so parity is exact): the system block body is
`"\n\n"` + `S` + `"\n\n"`, where for `TK-CHAT` `S` is the pinned default
`"Cutting Knowledge Date: December 2023\nToday Date: 26 Jul 2024"` and for
`TK-CHAT-SYS` `S` is the caller's `--system` text. Feeding that exact default
`S` through `TK-CHAT-SYS` therefore yields ids byte-identical to `TK-CHAT`; the
parity test pins this. The host clock is still never read (R9.2 of M4): the
dates remain pinned literals.

`CALL "TK-CHAT-SYS" USING TK-CHAT-Q TK-CHAT-Q-LEN TK-SYS TK-SYS-LEN TK-CHAT-IDS
TK-CHAT-CAP TK-CHAT-COUNT TK-CHAT-DIAG`

| # | Param | COBOL type | Dir | Meaning |
| --- | --- | --- | --- | --- |
| 1 | `TK-CHAT-Q` | `PIC X(1048576)` | in | the user question bytes |
| 2 | `TK-CHAT-Q-LEN` | `BINARY-LONG` | in | question byte length |
| 3 | `TK-SYS` | `PIC X(1048576)` | in | the custom system message bytes |
| 4 | `TK-SYS-LEN` | `BINARY-LONG` | in | system message byte length |
| 5 | `TK-CHAT-IDS` | `BINARY-LONG OCCURS 2048` group | out | the assembled prompt ids |
| 6 | `TK-CHAT-CAP` | `BINARY-LONG` | in | caller id capacity |
| 7 | `TK-CHAT-COUNT` | `BINARY-LONG` | out | number of ids produced |
| 8 | `TK-CHAT-DIAG` | group (`TK-CHAT-REQUIRED`, `TK-CHAT-BUDGET`) | out | over-budget / over-capacity report |

Result codes are `TK-CHAT`'s existing set (`TK-OK`, `TK-ERR-NOT-INIT`,
`TK-ERR-BUDGET`, `TK-ERR-OUTPUT-SMALL`, and any `TK-ENCODE` failure such as
`TK-ERR-BAD-UTF8`), unchanged. The two new LINKAGE records added to
`cobol/copy/tokenizer.cpy`:

```cobol
*> TK-CHAT-SYS extra parameters (additive; TK-CHAT parameters unchanged).
01  TK-SYS       PIC X(1048576).
01  TK-SYS-LEN   BINARY-LONG.
```

This is additive: existing records are untouched, so the four M4 programs
compile over the same layouts and produce byte-identical output. The copybook
change recompiles the tokenizer binaries, but the parity test and the M4 suite
confirm the bytes are unchanged.

### CLI argument access

Arguments are read with GnuCOBOL's built-in argv access, the same idiom
`tok-cli` uses: `ACCEPT CB-ARGC FROM ARGUMENT-NUMBER` gives the count, then for
each index i, `DISPLAY i UPON ARGUMENT-NUMBER` followed by `ACCEPT CB-ARG FROM
ARGUMENT-VALUE` reads the i-th argument into a `PIC X` buffer. The CLI scans
indices 1 … argc once, classifying each token as a known value flag (consume the
next index as its value), a known switch flag (consume nothing), or an error.
No C `argv` handling and no new C source (the "no C in this repository" rule).

### Non-obvious COBOL features used (one line each)

- `SAMPLER` is not `INITIAL`, so its `WORKING-STORAGE` PRNG state survives
  between `CALL`s (the KV-cache / platform persistence trick); every `ENTRY`
  ends in `GOBACK` and helpers follow all entries (running past a `GOBACK`-less
  entry crashed a wrapper in M2).
- A NaN is detected by self-inequality: for a `COMP-2` `x`, `IF x NOT = x` is
  true only when `x` is NaN; an infinity is detected by `COMPUTE d = x − x`
  then `IF d NOT = d` (finite → 0, ±inf → NaN), and `x < 0` distinguishes −inf.
- The 64-bit PRNG multiply has no 128-bit COBOL type, so it is done in two
  32-bit halves (see Data Models) where every partial product stays below 2^64
  and fits a `BINARY-DOUBLE UNSIGNED`.
- `DISPLAY i UPON ARGUMENT-NUMBER` then `ACCEPT ... FROM ARGUMENT-VALUE` reads
  the i-th command-line argument (GnuCOBOL's indexed argv access).
- Diagnostics, traced ids, counts, and timing go to stderr with `DISPLAY ...
  UPON SYSERR`; only decoded answer bytes go to stdout.
- `FUNCTION NUMVAL` / `FUNCTION NUMVAL-F` convert a validated numeric argument,
  but a manual digit/sign pre-scan enforces the strict base-ten-integer and
  decimal-number rules first (NUMVAL alone is too lenient).

## Data Models

### CLI configuration record (`CB-CONFIG`)

One `WORKING-STORAGE` record holds every parsed flag with its default and a
presence flag for conflict/requirement checks (R1, R2). Defaults are set before
the argv scan (R1.5).

```cobol
01  CB-CONFIG.
    05  CB-WEIGHTS-PATH   PIC X(4096) VALUE "models/cobotron/weights.bin".
    05  CB-TOKENIZER-PATH PIC X(4096) VALUE "models/cobotron/tokenizer.bin".
    05  CB-PROMPT         PIC X(8192).          *> --prompt user question
    05  CB-PROMPT-LEN     BINARY-LONG VALUE 0.
    05  CB-SYSTEM         PIC X(8192).          *> --system message
    05  CB-SYSTEM-LEN     BINARY-LONG VALUE 0.
    05  CB-MAX-TOKENS     BINARY-LONG VALUE 1800.
    05  CB-CONTEXT        BINARY-LONG VALUE 2048.
    05  CB-SEED           BINARY-LONG VALUE 42.
    05  CB-TOP-K          BINARY-LONG VALUE 0.
    05  CB-TOP-P          COMP-2 VALUE 1.0.
    05  CB-TEMPERATURE    COMP-2 VALUE 1.0.
    05  CB-MODE           BINARY-LONG VALUE 0.  *> 0 greedy, 1 temperature
    *> presence flags ("Y"/"N") for defaults, conflicts, and requirements:
    05  CB-HAS-PROMPT     PIC X VALUE "N".
    05  CB-HAS-SYSTEM     PIC X VALUE "N".
    05  CB-HAS-GREEDY     PIC X VALUE "N".
    05  CB-HAS-TEMP       PIC X VALUE "N".
    05  CB-HAS-TOPK       PIC X VALUE "N".
    05  CB-HAS-TOPP       PIC X VALUE "N".
    05  CB-HAS-TRACE      PIC X VALUE "N".
    05  CB-HAS-NO-TUI     PIC X VALUE "N".
    05  CB-HAS-HELP       PIC X VALUE "N".
    05  CB-HAS-VERSION    PIC X VALUE "N".
```

`CB-MODE` becomes 1 (Temperature_Sampling) when `--temperature` is present
(R8), otherwise stays 0 (Greedy_Sampling) (R1.8). Paths and prompt/system
lengths are the right-trimmed lengths of the fixed buffers; trailing spaces in a
prompt argument are dropped (a documented minor limitation, not relevant to the
acceptance prompt). A repeated flag simply overwrites its slot during the scan,
so the last occurrence wins (R1.4).

### Generator state

```cobol
01  CB-PROMPT-IDS.
    05  CB-PROMPT-ID   BINARY-LONG OCCURS 2048.  *> from TK-CHAT / TK-CHAT-SYS
01  CB-PROMPT-COUNT    BINARY-LONG.              *> P
01  CB-POS             BINARY-LONG.              *> current forward position
01  CB-EMITTED         BINARY-LONG VALUE 0.      *> emitted id count
01  CB-LOGITS.                                   *> current Logit_Vector
    05  CB-LOGITS-EL   COMP-1 OCCURS 128256.
01  CB-T0              COMP-2.  01  CB-T1  COMP-2.  *> prefill clock readings
01  CB-T2              COMP-2.  01  CB-T3  COMP-2.  *> decode clock readings
```

`CB-LOGITS` is passed to `FW-TOKEN` as its `FW-LOGITS` argument and to
`SM-SAMPLE` as `SM-LOGITS`; it is the single reused 128256-float buffer, so no
logit vector is copied (R6.7 retains it in place between the forward and the
next sample).

### Sampler candidate structures and PRNG state (`SM-`, private to `SAMPLER`)

```cobol
01  SM-MAXS           COMP-2.          *> max finite scaled logit
01  SM-CAND-COUNT     BINARY-LONG.     *> number of candidates in the window
01  SM-CAND.                           *> parallel candidate arrays
    05  SM-CAND-ID    BINARY-LONG OCCURS 128256.  *> candidate token id
    05  SM-CAND-S     COMP-2 OCCURS 128256.       *> candidate scaled logit
    05  SM-CAND-P     COMP-2 OCCURS 128256.       *> candidate probability
01  SM-PROB-SUM       COMP-2.          *> running normalizer
01  SM-PRNG-STATE     BINARY-DOUBLE UNSIGNED.     *> 64-bit PRNG state
78  SM-WINDOW         VALUE 30.0.      *> Candidate_Window (ln units)
```

The candidate arrays are sized to the full `Vocab_Size` so the degenerate case
(a nearly flat distribution where many tokens fall inside the window) never
overflows; in the common peaked case only a few are filled. The pipeline is:

1. **Scale** (R8.1): `s_i = logit_i / Temperature` for each i, kept as `COMP-2`.
2. **Max** (R8.2): one pass finds `SM-MAXS`, the maximum **finite** `s_i`
   (skipping NaN and −inf). If no finite `s_i` exists → `RETURN-CODE = -1`,
   no selectable token (R10.3).
3. **Window** (R8.2): a second pass keeps token i as a candidate when `s_i` is
   finite and `SM-MAXS − s_i ≤ SM-WINDOW`. The full vector is never sorted or
   fully exponentiated; only candidates are.
4. **Softmax** (R8.3): `p_j = EXP(s_j − SM-MAXS)` (so the largest candidate
   exponent is `EXP(0) = 1`, no overflow), `SM-PROB-SUM = Σ p_j`, then
   `p_j = p_j / SM-PROB-SUM`. Each `p_j ≥ 0` and they sum to 1 within 1e-5.
5. **Top-k** (R8.4): if `SM-TOP-K > 0` and `SM-CAND-COUNT > SM-TOP-K`, order
   candidates by probability descending (ties broken by smaller token id), keep
   the first `SM-TOP-K`, renormalize.
6. **Top-p** (R8.5): if `SM-TOP-P < 1.0`, order the kept candidates the same
   way, keep the shortest leading run whose cumulative probability ≥ `SM-TOP-P`,
   renormalize.
7. **Draw** (R8.6): one PRNG value `u ∈ [0, 1)`; arrange the final candidates in
   **ascending token-id order**; return the first whose running cumulative
   probability is strictly greater than `u`.

Greedy mode (R7) skips steps 1–7 entirely: a single argmax pass over all 128256
logits, skipping NaN, selecting the largest logit and the smallest id on a tie
(a strict `>` update gives the lowest-id tiebreak for free). If no eligible
logit exists (all NaN, or every eligible value is −inf) → `RETURN-CODE = -1`
(R10.1). Greedy never touches `SM-PRNG-STATE` (R7.3).

### PRNG: a 64-bit linear congruential generator (documented, no C)

The PRNG is Knuth's MMIX 64-bit LCG. Its state `S` is a `BINARY-DOUBLE UNSIGNED`
(C `uint64_t`). Seeding (`SM-SEED`) sets `S = SM-SEED-VALUE`. Each draw advances
the state **once** (the fixed per-draw amount of R9.4):

```
S  ←  (A · S + C)  mod 2^64      with  A = 6364136223846793005
                                        C = 1442695040888963407
```

Because COBOL has no 128-bit type and a 38-digit decimal intermediate cannot
hold a full 64×64 product, the multiply is computed in two 32-bit halves so
every partial product stays below 2^64 (it fits a `BINARY-DOUBLE UNSIGNED`).
With `S = Shi·2^32 + Slo` and `A = Ahi·2^32 + Alo` (each half 0 … 2^32−1):

```
cross = (Alo·Shi + Ahi·Slo)  mod 2^32          *> high half, low 32 bits kept
S     = (Alo·Slo + cross·2^32 + C)  mod 2^64   *> low 64 bits kept
```

Each of `Alo·Slo`, `Alo·Shi`, `Ahi·Slo` is a 32×32 product ≤ (2^32−1)^2 < 2^64.
`mod 2^32` is `FUNCTION MOD(x, 4294967296)` and `mod 2^64` keeps the low 64 bits
by subtracting `2^64` while the running value is ≥ `2^64` (at most a couple of
subtractions, since each addend is < 2^64). The uniform value takes the top 53
bits (an LCG's high bits are the strong ones) and scales to `[0, 1)`:

```
u = (S / 2048) · (1 / 9007199254740992)     *> (S >> 11) · 2^-53, in COMP-2
```

The whole update is integer arithmetic a GnuCOBOL program can execute
deterministically on any x86-64 host, so two runs with the same seed, inputs,
and thread setting produce identical draws (R9.2) and the Nth draw is a pure
function of the seed and N (R9.4).

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all
valid executions of a system — essentially, a formal statement about what the
system should do. Properties serve as the bridge between human-readable
specifications and machine-verifiable correctness guarantees.*

The Sampler is a pure function of its logit vector, parameters, and PRNG state,
and the TK-CHAT-SYS parity is a pure function of its inputs, so property-based
testing applies to these. The generation loop, CLI parsing, and streaming are
orchestration and side-effect behavior verified by the example-based unit test
and the end-to-end gate (see Testing Strategy), not by universal properties.

### Property 1: Greedy selects the smallest-id maximum

*For all* logit vectors that contain at least one eligible (non-NaN, non−inf)
element, greedy sampling returns the token id whose logit is the largest, and
when several ids share that largest logit it returns the smallest such id.

**Validates: Requirements 7.1, 7.2**

### Property 2: Greedy is independent of the seed

*For all* logit vectors and *for all* seeds, greedy sampling returns the same
token id regardless of the seed, and does not advance the PRNG.

**Validates: Requirements 7.3**

### Property 3: Seeded sampling is deterministic

*For all* logit vectors, sampling parameters, and seeds, two temperature-mode
draws that start from the same seed and use the same logits and parameters
return the same token id; consequently the draw for the Nth emitted token is a
pure function of the seed and N, because each draw advances the PRNG by the same
fixed single step.

**Validates: Requirements 9.1, 9.2, 9.3, 9.4**

### Property 4: The selection stays inside the candidate window

*For all* logit vectors with at least one finite scaled logit, temperature
sampling returns a token id that is one of the retained candidates, and that
id's temperature-scaled logit is within the Candidate_Window (30.0) of the
maximum finite scaled logit; a token whose scaled logit is more than the
Candidate_Window below the maximum is never returned.

**Validates: Requirements 8.1, 8.2, 8.6**

### Property 5: The candidate probabilities form a distribution

*For all* logit vectors with at least one finite scaled logit, the candidate
probabilities the Sampler builds (after softmax, and again after any top-k and
top-p truncation and renormalization) are each greater than or equal to 0 and
sum to 1 within a tolerance of 1e-5.

**Validates: Requirements 8.3, 8.4, 8.5**

### Property 6: Degenerate truncation collapses to the greedy argmax

*For all* logit vectors with a single strictly largest logit and *for all*
seeds, temperature sampling with a Top_K of 1, and temperature sampling with a
Top_P small enough to admit only the single most probable token, each return
that largest logit's token id (the smallest-id argmax).

**Validates: Requirements 8.4, 8.5, 8.7**

### Property 7: A degenerate logit vector is refused

*For all* logit vectors in which every element is Not-a-Number or negative
infinity, and *for all* temperature-mode vectors in which no scaled logit is a
finite value within the Candidate_Window of a finite maximum, the Sampler
reports that no token id is selectable and selects none, in both greedy and
temperature modes.

**Validates: Requirements 10.1, 10.3**

### Property 8: TK-CHAT-SYS reproduces the TK-CHAT framing

*For all* user questions, calling `TK-CHAT-SYS` with the default Llama system
message text produces a prompt-id list identical, id for id, to the list
`TK-CHAT` produces for the same question.

**Validates: Requirements 4.3, 4.4**

## Error Handling

The CLI maps every failure to exactly one of three process exit codes, matching
the requirements' exit-code model. `STOP RUN` uses `RETURN-CODE` as the process
exit status, so each path sets `RETURN-CODE` to the right code before stopping
(and a successful run sets it to 0, the M2 convention that keeps a passing run's
status clean).

| Exit code | Name | Stream | Conditions |
| --- | --- | --- | --- |
| 0 | Success_Exit_Code | — | generation ended normally (stop id, Max_Tokens, or Context_Limit, R6.5); or `--help`/`--version` printed (R3.1, R3.2) |
| 2 | Usage_Exit_Code | stderr (usage) | any bad argument (R2.1–R2.13): unknown flag, missing/`--`-prefixed value, non-integer or non-decimal value, out-of-range value, `--greedy` with a sampling flag, `--top-k`/`--top-p` without `--temperature`, or no `--prompt`/`--help`/`--version` |
| 1 | Runtime_Error_Exit_Code | stderr (diagnostic) | valid arguments but the run cannot complete: `TK-LOAD`/`WL-LOAD`/`RP-INIT` failure (R4.5), chat-template failure (R4.6), prompt id count ≥ Context_Limit (R4.7), or the Sampler reporting no selectable token (R10.2) |

Rules the error paths follow:

- **Usage messages name the fault** (R2.14): the message includes the offending
  flag (for an unknown flag, a missing value, a bad or out-of-range value, or a
  conflict) or the missing requirement (for the absent `--prompt`). Validation
  runs to completion-style: the first fault found during the single argv scan
  and the post-scan consistency checks (conflicts, `--prompt` presence) decides
  the message and the exit.
- **Help/version short-circuit before loading** (R3.1, R3.2, R3.4): if
  `--help` or `--version` is present the CLI prints and exits 0 without opening
  the weight or tokenizer files; `--help` wins when both are present (R3.3).
  These two are exempt from the `--prompt` requirement (R2.13).
- **Validation precedes loading**: a code-2 usage error is decided before any
  `TK-LOAD`/`WL-LOAD`, so a mistyped command never pays the model-load cost and
  is never confused with a code-1 model failure.
- **Load diagnostics name the step** (R4.5): the stderr line states which of
  tokenizer load / weight load / RoPE init failed, and for a weight or tokenizer
  format failure includes the loader's failing-check name (the M3/M4 diagnostic
  records), so a corrupted file is distinguishable from a missing one.
- **Prompt-too-long is a clean refusal** (R4.7): when the chat template returns
  more ids than fit the Context_Limit (or `TK-ERR-BUDGET`), the CLI reports the
  prompt id count and the Context_Limit and exits 1 with no token emitted.
- **No-selectable-token is surfaced, not papered over** (R10.2): if `SM-SAMPLE`
  returns −1 the Generator writes a diagnostic to stderr and exits 1 rather than
  emit a garbage token, making a numerical failure visible.
- **Streams stay separated** (R11.5, R11.6): only decoded answer bytes go to
  stdout; usage, diagnostics, traced ids, counts, and timing all go to stderr,
  so a consumer piping stdout receives exactly the answer text.

## Testing Strategy

Testing is dual: example-based COBOL unit tests and the integration gate verify
specific scenarios and wiring, while Python property tests verify the Sampler's
universal properties across many generated inputs. Per the project workflow,
each per-task test ends with a `make` command and a line it must print; full
model runs happen only at the M6 checkpoint/gate. Property tests use the
project's existing **Hypothesis** setup (the `COBOTRON_PBT` fast/full profiles),
never a hand-rolled framework, driving a thin COBOL harness over a binary record
exactly as the M2–M5 property drivers drive their harnesses.

### Property profiles

- **fast** (`COBOTRON_PBT=fast`, ~50 examples): run per task, the default of
  `make t`.
- **full** (`COBOTRON_PBT=full`, ≥ 100 examples): run at the M6 checkpoint and
  the final gate, satisfying the ≥ 100-iteration property-test requirement.

Each property test is tagged with a comment referencing its design property, in
the form **Feature: m6-generation-cli, Property N: <property text>**, and
implements exactly one design property with one Hypothesis test. All sampler
property drivers operate on **constructed** logit vectors through
`build/sampler-harness`, so they never run the model and stay well under a
minute each.

### Property → test mapping

| Property | Driver (`tests/python/`) | What varies / is asserted |
| --- | --- | --- |
| 1 Greedy smallest-id argmax | `test_sampler_greedy.py` | random 128256-logit vectors (incl. duplicated maxima); id == numpy lowest-index argmax |
| 2 Greedy seed-independence | `test_sampler_greedy.py` | same vector under many seeds → one constant id |
| 3 Seeded determinism | `test_sampler_determinism.py` | random logits/params/seed; two draws equal; several seeds |
| 4 Candidate-window soundness | `test_sampler_window.py` | random logits/temperature; returned id is a candidate within 30.0 of the max scaled logit |
| 5 Probability distribution | `test_sampler_window.py` | harness returns candidate count and probability sum ∈ [1−1e-5, 1+1e-5], all ≥ 0 |
| 6 Degenerate truncation → argmax | `test_sampler_topk_topp.py` | top-k=1 and single-token top-p over random vectors, every seed → smallest-id argmax |
| 7 Degenerate logits refused | `test_sampler_refuse.py` | all-NaN / all−inf / empty-window vectors → no-selectable, greedy and temperature |
| 8 TK-CHAT-SYS parity | the COBOL `build/test-chat-sys` (below) | default system text through TK-CHAT-SYS == TK-CHAT, id for id |

`tests/cobol/sampler-harness.cob` → `build/sampler-harness` reads one binary
record (mode, temperature, top-k, top-p, seed, and the 128256 logits) and writes
the selected id, the Result_Code, the candidate count, and the candidate
probability sum, mirroring the M5 `forward-harness` record idiom (fixed-length
`ORGANIZATION SEQUENTIAL`, Python packs/unpacks with `struct "<"`).

### Example-based and integration tests

**Sampler unit test (R13)** — `tests/cobol/test-sampler.cob` → `build/test-sampler`,
constructed logits, no model:
- strictly-largest logit → that id (R13.1);
- shared largest logit → smallest id (R13.2);
- temperature twice, same seed/params → equal ids (R13.3);
- Top_K = 1 with one strict max → that id for every seed tested (R13.4);
- Top_P admitting only the top token → that id for every seed tested (R13.5);
- every-element NaN/−inf → no selectable token reported (R13.6);
- on all pass, prints `SAMPLER TESTS: all passed` and exits 0 (R13.7); on any
  failure, names the failed assertion and exits non-zero (R13.8).
- **Command:** `make test-sampler` — **expected last line:** `SAMPLER TESTS: all passed`.

**TK-CHAT-SYS parity test (additive, Property 8)** — `tests/cobol/test-chat-sys.cob`
→ `build/test-chat-sys`: `TK-LOAD`s `models/cobotron/tokenizer.bin`, calls
`TK-CHAT` and `TK-CHAT-SYS` (with the default system text) on the acceptance
question, asserts the two id lists are equal id-for-id, and asserts `TK-CHAT`
still yields the 42 committed acceptance ids (`cobol/copy/acceptance-ids.cpy`).
No new transformers fixture: the custom-body case rides on the already-covered
`TK-ENCODE` path, and this test pins the TK-CHAT-SYS framing to the proven
TK-CHAT path. It lives beside the other tokenizer drivers and is built from the
four tokenizer programs plus the platform wrapper (no BLAS).
- **Command:** `make test-chat-sys` — **expected last line:** `CHAT-SYS TESTS: all passed`.

**End-to-end gate (R14)** — `tests/integration/m6-gate.sh`, run by `make test-m6`,
runs the real `build/cobotron` with a fixed `OPENBLAS_NUM_THREADS` and asserts:
- greedy acceptance run with `--trace-ids` and no `--system`: traced ids equal
  `[791, 6864, 315, 28702, 374, 73276, 13]` in order (R14.1) and stdout contains
  "The capital of Poland is Warsaw." (R14.2);
- two temperature runs with the same `--temperature`, `--seed`, `--prompt`, and
  thread setting produce identical stdout byte streams (R14.3) — run with a
  small `--max-tokens` to bound cost;
- a temperature run with `--max-tokens N` (small) emits exactly N ids and exits
  0 (R14.4);
- an unknown flag, `--temperature 0`, `--top-p 2`, `--context 4096`, and a run
  with no `--prompt` each exit 2 (R14.5);
- on all pass, prints a success line and exits 0 (R14.6); any failed check is
  named and the script exits non-zero (R14.7).
- **Command:** `make test-m6` — **expected last line:** `M6 TESTS: all passed`.

Only the gate runs the model (prefill of 42 ids plus a handful of decode steps
per run, with the bounded `--max-tokens` on the sampled runs), so it is a
checkpoint target, not a per-task test. All per-task sampler and parity tests
run in well under a minute on constructed inputs or a single tokenizer load.

### Build dependencies (Makefile)

- `build/obj/sampler.o` depends on `cobol/sampler.cob` and
  `cobol/copy/sampler.cpy` only (an explicit rule overriding the generic
  `build/obj/%.o` pattern), so a sampler edit recompiles only that object.
- `build/cobotron` links `cobol/cobotron.cob` (the `-x` main) with the sampler
  object, the seven M5 operator objects, the four tokenizer programs, the M3
  loader, and the two FFI wrappers, plus `-lopenblas`; `cobol/platform.cob`
  appears once (via the tokenizer source set), `cobol/blas.cob` and
  `cobol/weight-loader.cob` added once, so there is no duplicate symbol.
- `build/test-sampler` and `build/sampler-harness` link only their driver and
  `cobol/sampler.cob` (no BLAS, no platform).
- `build/test-chat-sys` links the four tokenizer programs, the platform wrapper,
  the shared and generated tokenizer copybooks (no BLAS), its driver source.
- Every binary uses the established compile-to-`$@.tmp`-then-rename discipline
  so a failed `cobc` leaves no stale binary. Only the changed COBOL recompiles;
  COBOL binaries are built one at a time (never two `make` runs in parallel).

### Documentation

`docs/` gains a short note on the sampler pipeline and the PRNG (the exact LCG
state update and the [0,1) mapping) and the CLI flags, updated in the same task
that adds the behavior, per the project's documentation rule.
