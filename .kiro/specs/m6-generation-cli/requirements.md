# Requirements Document

## Introduction

M6 of the COBOTRON roadmap. M5 proved the COBOL forward pass reproduces the Llama 3.2 1B Instruct logits stage for stage and that the argmax of the final logits is the fixture's first answer token. M6 turns that single-token forward pass into a running program: a generation loop that drives the forward pass position by position, a sampler that turns logits into a token id, and a command-line interface that wires a prompt, flags, and the converted model files to that loop. By the end of M6 the stub `cobol/cobotron.cob` is replaced by the real runtime that answers a chat-formatted prompt on the terminal.

The milestone adds one new runtime program for the sampler, rewrites the main program `cobol/cobotron.cob` to parse the command line and run the generation loop, a sampler unit-test driver, and an end-to-end integration gate:

1. A **Sampler** that turns a Logit_Vector into one token id, defaulting to greedy selection and, under a temperature, drawing from a pruned top-k/top-p distribution with a seeded pseudo-random generator so that the same seed gives the same text.
2. A **Generator** that prefills the prompt through the Forward_Pass, then loops (sample, emit, forward) until a Stop_Id, the token budget, or the context limit ends generation, counting tokens and timing the prefill and generation phases separately.
3. A **CLI** that parses the documented flags, applies the defaults, assembles the chat prompt through the M4 Chat_Template, loads the weights and tokenizer, prints usage on a bad argument, and streams the answer as plain text.
4. A **Sampler_Test** that exercises the Sampler on constructed logits, and an **M6_Gate** integration script that checks the greedy acceptance run, the determinism of seeded sampling, the token budget, and the rejection of bad arguments.

Milestone gate (from `roadmap.md`): a greedy run prints the acceptance fixture answer with the exact ids, and seeded sampling is deterministic.

Facts that shape the requirements (from the M5 forward pass `cobol/forward.cob` and `cobol/copy/forward.cpy`, the M4 tokenizer `cobol/copy/tokenizer.cpy`, the M2 platform wrapper `cobol/platform.cob` and `docs/wrappers.md`, the M1 `tests/fixtures/acceptance.json`, and the `tech.md` / `product.md` steering):

- The Forward_Pass entry `FW-TOKEN` (program `FORWARD`) takes a token id and a position index and writes a full Vocab_Size (128256) float32 Logit_Vector for that position; it is bit-identical across two calls with the same token id, position, KV_Cache contents, and OpenBLAS thread setting (M5 Requirement 8). The KV_Cache is reset through `KV-RESET` and accumulates keys and values across `FW-TOKEN` calls within one sequence.
- The M4 tokenizer exposes the chat template `TK-CHAT` (chat-formatted prompt ids from a user question, reproducing the default Llama system block), the encoder `TK-ENCODE`, and the decoder `TK-DECODE` (ids back to UTF-8 bytes). `TK-CHAT` on the acceptance question "What is the capital of Poland?" with no system override produces the 42 `prompt_ids` of the Acceptance_Fixture.
- The M2 Platform_Wrapper exposes `PF-CLOCK` (a monotonic clock reading in seconds as a C double), `PF-FLUSH` (`fflush(NULL)`, needed because DISPLAY output is buffered on a pipe or file), and `PF-IS-TTY`. Reaching glibc is only through this wrapper and OpenBLAS only through `cobol/blas.cob`; the FFI audit enforces this.
- The Acceptance_Fixture `tests/fixtures/acceptance.json` pins the 42 `prompt_ids`, the 7 greedy `answer_ids` `[791, 6864, 315, 28702, 374, 73276, 13]`, the `answer_text` "The capital of Poland is Warsaw.", and `stop_id` 128009. The greedy run emits exactly those 7 ids and then produces a Stop_Id, which ends generation and is not emitted.
- The stop ids are taken from `generation_config.json`, the set {128001, 128008, 128009} (`<|end_of_text|>`, `<|eom_id|>`, `<|eot_id|>`), a superset that includes both `<|end_of_text|>` and `<|eot_id|>`.

Out of scope for M6: the green-screen terminal UI and incremental redraw (M8); performance measurement and optimization (M7); the installer, lint, and full clean-clone suite (M9); multi-turn conversation and any model other than Llama 3.2 1B Instruct float32 (fixed project scope). M6 provides only the `--no-tui` plain-text streaming path and leaves the TUI hook for M8. M6 adds exactly one additive tokenizer entry point, TK-CHAT-SYS, to support a custom system message, and this addition leaves TK-CHAT and all existing M4 tokenizer behavior and fixtures byte-identical and unchanged; M6 does not change the forward pass or the weight format and composes them. This mirrors the additive header-scalars accessor that M5 added to the M3 loader without changing existing behavior.

## Glossary

- **Build_System**: the top-level `Makefile`, the entry point for every step, already carrying the M1 through M5 targets; M6 adds the `cobotron` runtime link, the `test-sampler` driver, and the `test-m6` gate.
- **Runtime_Binary**: `build/cobotron`, the single executable linked from the main program and the operator and sampler modules, compiled with `cobc -x -free -fstatic-call` and linked against OpenBLAS.
- **CLI**: the command-line front end inside the main program `cobol/cobotron.cob` (program-id `COBOTRON`, data prefix `CB-`) that parses arguments, applies defaults, loads the model files, and drives the Generator.
- **Generator**: the generation loop inside `cobol/cobotron.cob` that runs the Prefill_Phase and then the Decode_Phase over the Forward_Pass, Sampler, Tokenizer_Decoder, and KV_Cache.
- **Sampler**: the new COBOL program `cobol/sampler.cob` (program-id `SAMPLER`, data prefix `SM-`) that selects one token id from a Logit_Vector according to the Sampling_Mode and the sampling parameters, callable independently so a test can drive it on constructed logits.
- **Forward_Pass**: the M5 COBOL program `cobol/forward.cob` (program-id `FORWARD`, prefix `FW-`), entry `FW-TOKEN`, that reads a token id and a position index and writes a Vocab_Size Logit_Vector for that position, using the KV_Cache.
- **KV_Cache**: the M5 shared COBOL storage (program `cobol/kv-cache.cob`, entry `KV-RESET` among others) that holds keys and values across Forward_Pass calls within one sequence and is reset before a new sequence.
- **RoPE_Init**: the M5 program `cobol/rope-init.cob` (entry `RP-INIT`) that precomputes the rotary tables once after a successful weight load, required before the first Forward_Pass.
- **Weight_Loader**: the M3 COBOL program `cobol/weight-loader.cob` (program-id `WEIGHT-LOADER`, prefix `WL-`) that maps and validates the Weight_File and hands out tensor pointers and header scalars.
- **Tokenizer_Init**: the M4 program entry `TK-LOAD` (program `TOKENIZER-INIT`) that maps and validates the Tokenizer_File and sets the shared loaded state.
- **Chat_Template**: the M4 program entry `TK-CHAT` (program `TOKENIZER-CHAT`) that produces chat-formatted prompt ids from a user question and an optional system message, reproducing the default Llama system block.
- **Tokenizer_Decoder**: the M4 program entry `TK-DECODE` (program `TOKENIZER-DECODE`) that converts a list of token ids back to UTF-8 bytes.
- **Platform_Wrapper**: the M2 COBOL program `cobol/platform.cob` (program-id `PLATFORM`, prefix `PF-`), the only program allowed to call glibc, exposing `PF-CLOCK` (monotonic seconds), `PF-FLUSH` (flush buffered output), and `PF-IS-TTY`.
- **Weight_File**: `models/cobotron/weights.bin`, the converted float32 checkpoint; the default value of the `--weights` flag.
- **Tokenizer_File**: `models/cobotron/tokenizer.bin`, the converted tokenizer; the default value of the `--tokenizer` flag.
- **Logit_Vector**: the Vocab_Size (128256) float32 vector of scores the Forward_Pass writes for one position, one score per token id.
- **Sampling_Mode**: the token-selection mode, either Greedy_Sampling or Temperature_Sampling.
- **Greedy_Sampling**: selecting the token id with the largest logit, breaking a tie in favor of the smallest token id; the default Sampling_Mode.
- **Temperature_Sampling**: selecting a token id by drawing from a pruned, renormalized probability distribution built from the temperature-scaled logits, using the PRNG; selected when the `--temperature` flag is present.
- **Temperature**: the positive scaling value from `--temperature`; each logit is divided by the Temperature before the distribution is built.
- **Candidate_Window**: the log-space pruning threshold, 30.0 in natural-log units; a token is a candidate only when its temperature-scaled logit is within the Candidate_Window of the maximum temperature-scaled logit, so tokens more than the Candidate_Window below the maximum (contributing on the order of e^-30 to the distribution) are discarded without sorting or exponentiating the whole Logit_Vector.
- **Top_K**: the maximum number of highest-logit candidates kept before drawing, from `--top-k`; the value 0 means no count limit.
- **Top_P**: the cumulative-probability (nucleus) threshold in the inclusive range greater than 0 through 1, from `--top-p`; the value 1.0 means no nucleus truncation.
- **PRNG**: the deterministic pseudo-random number generator the Sampler uses for Temperature_Sampling, whose output sequence is fully determined by the Seed.
- **Seed**: the unsigned integer that initializes the PRNG, from `--seed`; the default is 42.
- **Max_Tokens**: the maximum number of tokens the Generator emits in the Decode_Phase, from `--max-tokens`; the default is 1800.
- **Context_Limit**: the maximum total sequence length (prompt ids plus generated ids) the Generator allows, from `--context`; the default is 2048 and the value may not exceed Max_Positions (2048).
- **Max_Positions**: the fixed model context length, 2048.
- **Vocab_Size**: 128256, the Logit_Vector length and the number of token ids.
- **Stop_Ids**: the set of token ids that end generation when produced, {128001, 128008, 128009} from `generation_config.json`; a Stop_Id is not emitted.
- **Prefill_Phase**: the Generator phase that runs one Forward_Pass per prompt id at ascending positions and retains the Logit_Vector of the final prompt position as the input to the Decode_Phase, without sampling a token during prefill.
- **Decode_Phase**: the Generator phase that repeats sample, emit, and Forward_Pass for each generated token until an ending condition.
- **Prompt_Ids**: the token ids produced by the Chat_Template for the user question and optional system message, the input to the Prefill_Phase.
- **Acceptance_Fixture**: `tests/fixtures/acceptance.json`, holding the 42 `prompt_ids`, the 7 greedy `answer_ids` `[791, 6864, 315, 28702, 374, 73276, 13]`, the `answer_text` "The capital of Poland is Warsaw.", and `stop_id` 128009.
- **Sampler_Test**: the COBOL test driver `tests/cobol/test-sampler.cob`, built to `build/test-sampler`, that drives the Sampler on constructed Logit_Vectors and prints `SAMPLER TESTS: all passed` and exits 0 on success.
- **M6_Gate**: the end-to-end integration gate (make target `test-m6` with its supporting shell script under `tests/integration/`) that runs the Runtime_Binary and checks the greedy acceptance run, seeded determinism, the token budget, and bad-argument rejection.
- **Success_Exit_Code**: the process exit code 0, meaning the run completed normally.
- **Usage_Exit_Code**: the process exit code 2, meaning an argument was missing, unknown, out of range, or conflicting.
- **Runtime_Error_Exit_Code**: the process exit code 1, meaning the run started with valid arguments but could not complete (a failed model load, a prompt that does not fit the context, or a Logit_Vector with no selectable token).

## Requirements

### Requirement 1: Parse the command line and apply defaults

**User Story:** As a user, I want the runtime to accept the documented flags and sensible defaults, so that I can ask a question without supplying every option.

#### Acceptance Criteria

1. THE CLI SHALL accept the flags `--weights`, `--tokenizer`, `--prompt`, `--system`, `--max-tokens`, `--greedy`, `--temperature`, `--top-k`, `--top-p`, `--seed`, `--context`, `--trace-ids`, `--no-tui`, `--version`, and `--help`, appearing in any order on the command line.
2. WHEN a value-taking flag (one of `--weights`, `--tokenizer`, `--prompt`, `--system`, `--max-tokens`, `--temperature`, `--top-k`, `--top-p`, `--seed`, or `--context`) is present, THE CLI SHALL record as that flag's value the command-line argument immediately following the flag.
3. WHEN a boolean switch flag (one of `--greedy`, `--trace-ids`, `--no-tui`, `--version`, or `--help`) is present, THE CLI SHALL set that flag and SHALL consume no following argument as a value.
4. WHEN a flag appears more than once on the command line, THE CLI SHALL apply the value or switch state of the last occurrence of that flag.
5. THE CLI SHALL leave every flag not present on the command line at its default value.
6. WHEN the `--weights` flag is absent, THE CLI SHALL use the Weight_File path `models/cobotron/weights.bin`.
7. WHEN the `--tokenizer` flag is absent, THE CLI SHALL use the Tokenizer_File path `models/cobotron/tokenizer.bin`.
8. WHEN no sampling flag (`--greedy`, `--temperature`, `--top-k`, or `--top-p`) is present, THE CLI SHALL set the Sampling_Mode to Greedy_Sampling.
9. WHEN the `--seed` flag is absent, THE CLI SHALL set the Seed to 42.
10. WHEN the `--max-tokens` flag is absent, THE CLI SHALL set the Max_Tokens to 1800.
11. WHEN the `--context` flag is absent, THE CLI SHALL set the Context_Limit to 2048.
12. WHEN the `--top-k` flag is absent, THE CLI SHALL set the Top_K to 0, meaning no count limit.
13. WHEN the `--top-p` flag is absent, THE CLI SHALL set the Top_P to 1.0, meaning no nucleus truncation.

### Requirement 2: Reject invalid arguments with a usage message

**User Story:** As a user, I want a clear usage message and a distinct exit code when I pass a bad argument, so that I can tell a mistyped command from a model failure.

#### Acceptance Criteria

1. IF an argument names a flag the CLI does not accept, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
2. IF a flag that requires a value is the last command-line argument, or is immediately followed by an argument that begins with `--` rather than a value, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
3. IF the value of `--max-tokens`, `--top-k`, `--seed`, or `--context` is not a base-ten integer, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
4. IF the value of `--temperature` or `--top-p` is not a decimal number, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
5. IF the `--temperature` value is less than or equal to 0, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
6. IF the `--top-p` value is less than or equal to 0 or greater than 1, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
7. IF the `--top-k` value is less than 0, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
8. IF the `--max-tokens` value is less than 1, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
9. IF the `--context` value is less than 1 or greater than Max_Positions (2048), THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
10. IF the `--seed` value is less than 0, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
11. IF the `--greedy` flag is present together with any of `--temperature`, `--top-k`, or `--top-p`, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
12. IF `--top-k` or `--top-p` is present while `--temperature` is absent, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
13. IF neither `--prompt`, `--help`, nor `--version` is present, THEN THE CLI SHALL write a usage message to standard error and SHALL terminate with the Usage_Exit_Code.
14. WHEN the CLI writes a usage message, THE CLI SHALL name the offending flag or the missing requirement in that message.

### Requirement 3: Report version and help

**User Story:** As a user, I want `--help` and `--version` to print and exit, so that I can read the options and confirm the build without running the model.

#### Acceptance Criteria

1. WHEN the `--help` flag is present, THE CLI SHALL write to standard output the program name and a list of every accepted flag with its purpose and default, and SHALL terminate with the Success_Exit_Code without loading the Weight_File or the Tokenizer_File.
2. WHEN the `--version` flag is present, THE CLI SHALL write to standard output a single line naming the program and its version, and SHALL terminate with the Success_Exit_Code without loading the Weight_File or the Tokenizer_File.
3. WHERE both `--help` and `--version` are present, THE CLI SHALL honor `--help` and SHALL terminate with the Success_Exit_Code.
4. WHEN the `--help` or `--version` flag is present, THE CLI SHALL NOT require the `--prompt` flag.

### Requirement 4: Load the model files and build the prompt

**User Story:** As a user, I want the runtime to load the weights and tokenizer and turn my question into chat-formatted ids, so that generation starts from the same prompt the reference uses.

#### Acceptance Criteria

1. WHEN the arguments are valid and no `--help` or `--version` flag is present, THE CLI SHALL load the Tokenizer_File at the `--tokenizer` path through Tokenizer_Init and SHALL load and validate the Weight_File at the `--weights` path through the Weight_Loader before building the prompt.
2. WHEN the Weight_Loader load succeeds, THE CLI SHALL run RoPE_Init before the first Forward_Pass.
3. WHEN the model files are loaded, THE CLI SHALL build the Prompt_Ids by calling the Chat_Template with the `--prompt` value as the user question and, where the `--system` flag is present, the `--system` value as the system message.
4. WHEN the `--prompt` value is the acceptance question "What is the capital of Poland?" and the `--system` flag is absent, THE Chat_Template SHALL produce the 42 Prompt_Ids of the Acceptance_Fixture.
5. IF the Tokenizer_Init load, the Weight_Loader load, or RoPE_Init fails, THEN THE CLI SHALL write a diagnostic message to standard error that names the failed step and SHALL terminate with the Runtime_Error_Exit_Code.
6. IF building the Prompt_Ids through the Chat_Template fails, THEN THE CLI SHALL write a diagnostic message to standard error and SHALL terminate with the Runtime_Error_Exit_Code.
7. IF the number of Prompt_Ids is greater than or equal to the Context_Limit, THEN THE CLI SHALL write a diagnostic message to standard error that reports the Prompt_Ids count and the Context_Limit and SHALL terminate with the Runtime_Error_Exit_Code, leaving no token emitted.

### Requirement 5: Prefill the prompt

**User Story:** As the Generator, I want to feed the prompt through the forward pass position by position, so that the key/value cache holds the whole prompt before the first token is sampled.

#### Acceptance Criteria

1. WHEN the Prefill_Phase begins, THE Generator SHALL reset the KV_Cache through `KV-RESET` once before the first Forward_Pass of the sequence.
2. WHEN the Prefill_Phase runs over the Prompt_Ids, THE Generator SHALL call the Forward_Pass once for each prompt id in order, passing prompt id at index i (0-based) with position index i.
3. WHILE processing any prompt position of the Prefill_Phase, THE Generator SHALL NOT sample a token and SHALL NOT emit a token.
4. WHEN the Prefill_Phase reaches the final prompt position, THE Generator SHALL retain the Logit_Vector the Forward_Pass produced at that final prompt position as the first current Logit_Vector handed to the Decode_Phase, without sampling a token during the Prefill_Phase.
5. WHEN the Prefill_Phase has processed a prompt of P ids at positions 0 through P minus 1, THE Generator SHALL place the first generated token at position P.

### Requirement 6: Run the generation loop and stop correctly

**User Story:** As a user, I want generation to continue until the model finishes, the budget is spent, or the context fills, so that the answer is complete and bounded.

#### Acceptance Criteria

1. WHILE no ending condition has occurred, THE Generator SHALL perform exactly one sampling step per emitted token id, each step in order sampling one token id from the current Logit_Vector, emitting the sampled token id, and calling the Forward_Pass with the sampled token id at the next position to produce the next current Logit_Vector, so that the first sampling step draws from the Logit_Vector the Prefill_Phase produced at the final prompt position and no Logit_Vector is sampled more than once.
2. WHEN the Sampler selects a token id that is a member of the Stop_Ids, THE Generator SHALL end generation and SHALL NOT emit that token id.
3. WHEN the count of emitted token ids reaches the Max_Tokens, THE Generator SHALL end generation.
4. WHEN emitting a further token id would require a position index equal to the Context_Limit, THE Generator SHALL end generation before sampling at that position.
5. WHEN generation ends, THE Generator SHALL terminate the process with the Success_Exit_Code.
6. WHEN the Generator calls the Forward_Pass during the Decode_Phase, THE Generator SHALL pass the position index equal to the Prompt_Ids count plus the number of token ids already emitted.
7. WHEN the Decode_Phase has emitted an id, THE Generator SHALL use the Logit_Vector produced by the Forward_Pass for that emitted id as the input to the next sampling step.

### Requirement 7: Greedy sampling

**User Story:** As a user, I want greedy decoding by default with a deterministic tie-break, so that a greedy run reproduces the reference answer exactly.

#### Acceptance Criteria

1. WHEN the Sampling_Mode is Greedy_Sampling, THE Sampler SHALL select the token id, among all token ids 0 through Vocab_Size minus 1, whose logit is the largest in the Logit_Vector.
2. WHEN the Sampling_Mode is Greedy_Sampling and two or more token ids share the largest logit, THE Sampler SHALL select the smallest such token id.
3. WHEN the Sampling_Mode is Greedy_Sampling, THE Sampler SHALL NOT draw from the PRNG and SHALL NOT depend on the Seed.
4. WHEN the Sampling_Mode is Greedy_Sampling and the Logit_Vector is the final-position Logit_Vector of the acceptance prompt, THE Sampler SHALL select token id 791, the first `answer_id` of the Acceptance_Fixture.

### Requirement 8: Temperature sampling pipeline

**User Story:** As a user, I want temperature sampling that prunes to a small candidate set before applying top-k and top-p, so that sampling is affordable without sorting all 128256 logits.

#### Acceptance Criteria

1. WHEN the Sampling_Mode is Temperature_Sampling, THE Sampler SHALL divide every logit by the Temperature to form the scaled logits before building the candidate set.
2. WHEN the Sampler builds the candidate set, THE Sampler SHALL keep a token id as a candidate only where the difference between the maximum scaled logit and that token id's scaled logit is less than or equal to the Candidate_Window (30.0), and SHALL NOT sort or exponentiate the full Logit_Vector.
3. WHEN the Sampler converts the candidate scaled logits to probabilities, THE Sampler SHALL subtract the maximum candidate scaled logit from each candidate scaled logit before exponentiating, and SHALL divide each exponential by the sum of the candidate exponentials, so that the candidate probabilities are each greater than or equal to 0 and sum to 1 within a tolerance of 1e-5.
4. WHERE the Top_K is greater than 0 and the candidate count exceeds the Top_K, THE Sampler SHALL keep the Top_K candidates with the largest probabilities, breaking a tie in favor of the smaller token id, and SHALL renormalize the kept probabilities to sum to 1.
5. WHERE the Top_P is less than 1.0, THE Sampler SHALL order the kept candidates by probability from largest to smallest, breaking a tie in favor of the smaller token id, SHALL keep the shortest leading run of candidates whose cumulative probability is greater than or equal to the Top_P, and SHALL renormalize the kept probabilities to sum to 1.
6. WHEN the Sampler draws a token id, THE Sampler SHALL draw one value from the PRNG as a uniform number in the half-open interval from 0 inclusive to 1 exclusive, SHALL arrange the final renormalized candidate probabilities in ascending token-id order, and SHALL select the first candidate whose running cumulative probability is strictly greater than the drawn value.
7. WHEN the Sampling_Mode is Temperature_Sampling and both the Top_K and the Top_P leave every candidate in place, THE Sampler SHALL draw from the full temperature-scaled candidate distribution.

### Requirement 9: Deterministic seeded sampling

**User Story:** As a user, I want the same seed to give the same text, so that a sampled run is reproducible and testable.

#### Acceptance Criteria

1. WHEN the Sampler initializes the PRNG, THE Sampler SHALL initialize the PRNG from the Seed so that the PRNG output sequence is fully determined by the Seed.
2. WHEN two runs use the same Seed, the same flags, the same `--prompt` and `--system` values, the same model files, and the same OpenBLAS thread setting, THE Generator SHALL emit an identical sequence of token ids.
3. WHEN two runs use the same inputs as in criterion 2 except for different Seed values, THE Generator SHALL each emit a deterministic token-id sequence for its own Seed.
4. WHEN the Sampler advances the PRNG for one draw, THE Sampler SHALL advance the PRNG state by the same fixed amount on every draw, so that the draw for the Nth emitted token depends only on the Seed and N.

### Requirement 10: Refuse a degenerate logit vector

**User Story:** As a user, I want the runtime to stop with an error rather than emit a garbage token when the logits carry no information, so that a numerical failure is visible.

#### Acceptance Criteria

1. IF every element of the Logit_Vector presented to the Sampler is Not-a-Number or negative infinity, THEN THE Sampler SHALL report to the Generator that no token id is selectable and SHALL select no token id.
2. WHEN the Sampler reports that no token id is selectable, THE Generator SHALL write a diagnostic message to standard error and SHALL terminate with the Runtime_Error_Exit_Code.
3. IF the Sampling_Mode is Temperature_Sampling and the candidate set is empty because no scaled logit is a finite value within the Candidate_Window of a finite maximum, THEN THE Sampler SHALL report that no token id is selectable.

### Requirement 11: Stream the answer as plain text

**User Story:** As a user, I want each token printed as it is produced in plain text, so that I see the answer appear incrementally in a terminal or a pipe.

#### Acceptance Criteria

1. WHEN the Generator emits a token id that is not a Stop_Id, THE Generator SHALL write to standard output the UTF-8 bytes that the Tokenizer_Decoder produces for the emitted token ids, so that the complete standard-output byte stream equals the Tokenizer_Decoder output for the full ordered list of emitted token ids.
2. WHEN the Generator writes output for an emitted token id, THE Generator SHALL flush buffered output through the Platform_Wrapper `PF-FLUSH` so that the bytes appear before the next Forward_Pass runs.
3. WHERE the `--trace-ids` flag is present, THE Generator SHALL write each emitted token id, in order, as a base-ten integer on its own line to standard error.
4. WHERE the `--trace-ids` flag is absent, THE Generator SHALL write no token ids to standard error.
5. THE Generator SHALL write the decoded answer text only to standard output.
6. THE Generator SHALL write diagnostics, timing information, and traced token ids only to standard error.
7. WHERE the `--no-tui` flag is present, THE Generator SHALL stream plain text with no terminal control sequences.
8. THE Generator SHALL stream plain text with no terminal control sequences whether or not the `--no-tui` flag is present, because the terminal UI is deferred to M8.

### Requirement 12: Count tokens and time the phases

**User Story:** As a user, I want to see how many tokens ran and how long prefill and generation took, so that I can judge throughput ahead of the M7 performance work.

#### Acceptance Criteria

1. WHEN the Generator finishes, THE Generator SHALL report to standard error the number of prompt ids and the number of emitted token ids.
2. WHEN the Generator runs the Prefill_Phase, THE Generator SHALL measure the wall-clock duration of the Prefill_Phase through the Platform_Wrapper `PF-CLOCK`, reading the clock once before and once after the phase.
3. WHEN the Generator runs the Decode_Phase, THE Generator SHALL measure the wall-clock duration of the Decode_Phase through the Platform_Wrapper `PF-CLOCK`, reading the clock once before and once after the phase.
4. WHEN the Generator finishes, THE Generator SHALL report the Prefill_Phase duration and the Decode_Phase duration to standard error as two separate values in seconds.

### Requirement 13: Sampler unit test

**User Story:** As a developer, I want the sampler tested on constructed logits, so that each selection rule is verified without running the whole model.

#### Acceptance Criteria

1. WHEN the Sampler_Test runs greedy selection on a constructed Logit_Vector with one strictly largest logit, THE Sampler_Test SHALL assert that the Sampler returns the token id of that largest logit.
2. WHEN the Sampler_Test runs greedy selection on a constructed Logit_Vector in which the largest logit is shared by two or more token ids, THE Sampler_Test SHALL assert that the Sampler returns the smallest of those token ids.
3. WHEN the Sampler_Test runs Temperature_Sampling twice on the same constructed Logit_Vector with the same Seed and the same sampling parameters, THE Sampler_Test SHALL assert that the two returned token ids are equal.
4. WHEN the Sampler_Test runs Temperature_Sampling with a Top_K of 1 on a constructed Logit_Vector with one strictly largest logit, THE Sampler_Test SHALL assert that the Sampler returns the token id of that largest logit for every Seed tested.
5. WHEN the Sampler_Test runs Temperature_Sampling with a Top_P that admits only the single most probable token, THE Sampler_Test SHALL assert that the Sampler returns that token id for every Seed tested.
6. WHEN the Sampler_Test runs the Sampler on a constructed Logit_Vector whose every element is Not-a-Number or negative infinity, THE Sampler_Test SHALL assert that the Sampler reports no selectable token id.
7. WHEN every Sampler_Test assertion passes, THE Sampler_Test SHALL write `SAMPLER TESTS: all passed` to standard output and SHALL terminate with the Success_Exit_Code.
8. IF any Sampler_Test assertion fails, THEN THE Sampler_Test SHALL write a message naming the failed assertion and SHALL terminate with a non-zero exit code.

### Requirement 14: End-to-end M6 gate

**User Story:** As a developer, I want one integration gate that proves the greedy acceptance run, determinism, the budget, and bad-argument handling, so that passing it clears the milestone.

#### Acceptance Criteria

1. WHEN the M6_Gate runs the Runtime_Binary greedily with the `--prompt` value "What is the capital of Poland?" and the `--trace-ids` flag and no `--system` flag, THE M6_Gate SHALL assert that the traced emitted token ids equal the Acceptance_Fixture `answer_ids` `[791, 6864, 315, 28702, 374, 73276, 13]` in order.
2. WHEN the M6_Gate runs the greedy acceptance run of criterion 1, THE M6_Gate SHALL assert that the standard-output text contains the Acceptance_Fixture `answer_text` "The capital of Poland is Warsaw.".
3. WHEN the M6_Gate runs the Runtime_Binary twice with the same `--temperature`, the same `--seed`, the same `--prompt`, and the same OpenBLAS thread setting, THE M6_Gate SHALL assert that the two standard-output byte streams are identical.
4. WHEN the M6_Gate runs the Runtime_Binary with `--temperature` and a `--max-tokens` value N smaller than the length of an unbounded answer for the same prompt, THE M6_Gate SHALL assert that the run emits exactly N token ids and terminates with the Success_Exit_Code.
5. WHEN the M6_Gate runs the Runtime_Binary with an unknown flag, with `--temperature 0`, with `--top-p 2`, with `--context 4096`, and with no `--prompt`, THE M6_Gate SHALL assert that each such run terminates with the Usage_Exit_Code (2).
6. WHEN every M6_Gate assertion passes, THE M6_Gate SHALL write a final line reporting success and SHALL terminate with the Success_Exit_Code.
7. IF any M6_Gate assertion fails, THEN THE M6_Gate SHALL write a message naming the failed check and SHALL terminate with a non-zero exit code.
