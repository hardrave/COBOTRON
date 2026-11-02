# Requirements Document

## Introduction

M1 of the COBOTRON roadmap. M1 sets up the toolchain, gets the Llama 3.2 1B Instruct checkpoint onto the machine, converts the checkpoint into two binary files that COBOL can read with mmap and no JSON parser, and records reference fixtures from Hugging Face transformers. M1 contains Python, shell and a Makefile, plus one small COBOL test driver that proves the compiler and OpenBLAS link. The COBOL readers for the converted files come in M3 (weights) and M4 (tokenizer).

Milestone gate (from `roadmap.md`): `make convert` run twice gives byte-identical files, and `tests/fixtures/acceptance.json` exists.

Facts that shape the requirements:

- The checkpoint stores bfloat16 weights. Converting bfloat16 to float32 is exact: every bfloat16 value has exactly one float32 value. The converted values must therefore equal what transformers uses when it loads the model with `torch_dtype=torch.float32`.
- The model ties its input and output embeddings. The checkpoint has no `lm_head.weight`, and the output projection reuses `model.embed_tokens.weight`.
- The float32 tensor data is 1,235,814,400 values, which is 4,943,257,600 bytes. That is more than 4 GiB, so every offset and length in the weight file needs 64 bits.
- The Llama 3 `tokenizer.json` sets `ignore_merges: true`. When a whole pretoken is already a vocabulary entry, the tokenizer emits that entry without running BPE. The tokenizer file must carry this flag.
- `generation_config.json` enables sampling (temperature 0.6, top_p 0.9). The acceptance fixture must override this to get greedy decoding.
- The Llama 3.2 chat template inserts "Today Date" from the system clock unless `date_string` is passed. The fixture pins it.
- `roadmap.md` expects the acceptance prompt to be 42 ids. M1 measures and records the actual count. M1 does not assume it.
- The files in the Primary_Source (`meta-llama`) and the Mirror_Source (`unsloth`) may or may not be byte-identical. The Checkpoint_Lock therefore gives each source its own entry, and the Primary_Source entry exists only when the lock was created with an HF_Token that can read the gated repository.
- On the stock compiler, reading and hashing the whole 4.9 GB tensor payload in COBOL would take over an hour. The Weight_File therefore carries two checksums: a small Header_Checksum that the COBOL Weight_Loader checks at every start, and a Payload_Checksum that only the offline Python tools check.

Out of scope for M1: the COBOL weight loader, the numpy oracle and the tests that the COBOL weight loader refuses corrupted files (M3); the COBOL tokenizer (M4). The corruption tests of the Python readers (Requirement 9 criterion 5 and Requirement 13 criterion 6) are part of M1.

## Glossary

- **Build_System**: the top-level `Makefile`, the entry point for every step.
- **Bootstrap_Script**: `scripts/bootstrap.sh`, which checks for the required Ubuntu packages and installs the missing ones.
- **Required_Packages**: the Ubuntu 24.04 packages `gnucobol3`, `libopenblas-dev`, `python3.12`, `python3.12-venv`, `gcc` and `make`.
- **Toolchain_Test**: the COBOL test driver `tests/cobol/test-toolchain.cob`. It builds to `build/test-toolchain`, calls OpenBLAS `sgemv_` and checks the result.
- **Venv**: the Python 3.12 virtual environment in `.venv/`.
- **Pinned_Requirements**: the committed file listing every Python package installed into the Venv with an exact `==` version. It includes `torch==2.6.0` (CPU wheel), `transformers==4.48.3`, `safetensors`, `numpy`, `tokenizers`, `huggingface_hub` and `ruff`.
- **Linter**: ruff, run by the Build_System in both check mode and format-check mode over `tools/` and `tests/python/`.
- **Checkpoint**: the Hugging Face files in `models/Llama-3.2-1B-Instruct/`: `config.json`, `generation_config.json`, `model.safetensors`, `tokenizer.json`, `tokenizer_config.json`, `special_tokens_map.json`.
- **Primary_Source**: the gated Hugging Face repository `meta-llama/Llama-3.2-1B-Instruct`.
- **Mirror_Source**: the ungated Hugging Face repository `unsloth/Llama-3.2-1B-Instruct`.
- **HF_Token**: a Hugging Face access token, read from the `HF_TOKEN` environment variable or from the git-ignored file `.hf_token`.
- **Checkpoint_Lock**: a committed file that lists, for each accepted source, the expected SHA-256 of each Checkpoint file and the repository revision (commit hash) of that source. The Checkpoint_Lock always has a Mirror_Source entry. The Checkpoint_Lock has a Primary_Source entry only if the lock was created with an HF_Token that has access to the gated repository (Requirement 5 criterion 12). Each source has its own entry because the files of the two sources may or may not be byte-identical.
- **Downloader**: the program behind `make download` that fetches the Checkpoint.
- **Architecture_Constants**: the values fixed in `tech.md`: hidden size 2048, 16 layers, 32 attention heads, 8 key/value heads, head_dim 64, intermediate size 8192, vocabulary size 128256, RMSNorm epsilon 1e-5, RoPE theta 500000, RoPE scaling type `llama3`, tied word embeddings, activation `silu`, and the special token ids 128000, 128001, 128006, 128007 and 128009. They also include the RoPE scaling parameters factor 32.0, low_freq_factor 1.0, high_freq_factor 4.0 and original_max_position_embeddings 8192. `tech.md` lists the RoPE scaling type and all four RoPE scaling parameters, and M1 confirms every Architecture_Constant against `config.json` (Requirement 6). All Architecture_Constants are defined in the one constants module of Requirement 6 criterion 7.
- **Config_Checker**: the program behind `make check-config`. It compares `config.json` with the Architecture_Constants.
- **Weight_Converter**: the program that writes the Weight_File from `model.safetensors`.
- **Weight_File**: the converted weight file, `models/cobotron/weights.bin`.
- **Weight_Header**: the fixed-size block at offset 0 of the Weight_File.
- **Header_Checksum**: the unsigned 64-bit checksum stored in the Weight_Header. It covers the Weight_Header bytes, with both checksum fields read as zero, followed by all Tensor_Directory bytes (Requirement 7 criterion 5).
- **Payload_Checksum**: the SHA-256 of the Weight_File tensor data region, from the data offset to the end of the file with padding included, stored as 32 raw bytes in the Weight_Header (Requirement 7 criterion 12).
- **Weight_Loader**: the COBOL program, written in M3, that opens the Weight_File at run time and hands out tensor pointers. M1 only fixes what the Weight_Loader checks at start-up (Requirement 7 criterion 13).
- **Tensor_Directory**: the table of fixed-size entries in the Weight_File, one entry per tensor, with name, shape, byte offset and byte length.
- **Canonical_Order**: the documented tensor order: the token embedding, then for each layer 0 to 15 the attention norm, wq, wk, wv, wo, FFN norm, w1 (gate), w3 (up) and w2 (down), then the final norm. That is 146 tensors.
- **Weight_Reader**: the Python module in `tools/` that parses and validates a Weight_File. M1 uses it in tests; M3 builds the oracle on it.
- **Weight_Inspector**: the command behind `make inspect-weights` that prints the Weight_Header and the Tensor_Directory as text.
- **Tokenizer_Converter**: the program that writes the Tokenizer_File from `tokenizer.json`.
- **Tokenizer_File**: the converted tokenizer file, `models/cobotron/tokenizer.bin`.
- **Token_Bytes**: the raw byte string of a token, after undoing the GPT-2 byte-to-unicode mapping that `tokenizer.json` uses for byte-level BPE.
- **Regular_Token**: a token in `tokenizer.json` `model.vocab` (ids 0 to 127999).
- **Special_Token**: a token in `tokenizer.json` `added_tokens` (ids 128000 to 128255).
- **Sorted_Index**: the table of Regular_Token ids in the Tokenizer_File, ordered by Token_Bytes under unsigned byte-wise comparison, for binary search from bytes to id.
- **Merge_Table**: the table of BPE merges in the Tokenizer_File. Each entry is a left id, a right id, a rank and a result id, sorted by (left id, right id).
- **Pretokenizer_Regex**: the regular expression in the `Split` step of the `tokenizer.json` pre-tokenizer.
- **Class_Tables**: the three tables of sorted, non-overlapping, inclusive code point ranges in the Tokenizer_File, one for each character class that the Pretokenizer_Regex uses: letters (`\p{L}`), numbers (`\p{N}`) and whitespace (`\s`). The Contraction_Letter_Sets are stored in the same range form.
- **Contraction_Letter_Sets**: the eight code point range tables in the Tokenizer_File, one for each distinct letter in the Pretokenizer_Regex contraction alternatives (`'s`, `'t`, `'re`, `'ve`, `'m`, `'ll`, `'d`): `d`, `e`, `l`, `m`, `r`, `s`, `t` and `v`. Each Contraction_Letter_Set holds the code points that the Pretokenizer_Regex matches case-insensitively for its letter.
- **Unicode_Scalar_Value**: any code point from U+0000 to U+10FFFF except the surrogates U+D800 to U+DFFF.
- **Tokenizer_Reader**: the Python module in `tools/` that parses and validates a Tokenizer_File.
- **Tokenizer_Inspector**: the command behind `make inspect-tokenizer` that prints the Tokenizer_File header and section summaries as text.
- **Converters**: the Weight_Converter and the Tokenizer_Converter together.
- **Fixture_Generator**: the program behind `make fixtures` that writes the fixtures under `tests/fixtures/` using transformers and tokenizers.
- **Acceptance_Prompt**: the user message "What is the capital of Poland?".
- **Pinned_Date**: the template date string `26 Jul 2024`, passed to the chat template as `date_string`.
- **Acceptance_Fixture**: `tests/fixtures/acceptance.json`.
- **Tokenizer_Fixture**: `tests/fixtures/tokenizer-cases.json`.
- **Format_Docs**: `docs/weight-format.md` and `docs/tokenizer-format.md`.
- **M1_Test_Suite**: the M1 tests run by `make test`, listed in Requirement 18 criterion 2. The fixtures determinism test is not part of it.
- **M1 test drivers**: each driver prints the pass line shown on success.
  - **config check test**: `tests/python/test_config_check.py` (Requirement 6), `CONFIG-CHECK TESTS: all passed`.
  - **weight layout test**: `tests/python/test_weight_layout.py` (Requirement 7), `WEIGHT-LAYOUT TESTS: all passed`.
  - **weight content test**: `tests/python/test_weight_content.py` (Requirement 8), `WEIGHT-CONTENT TESTS: all passed`.
  - **weight reader test**: `tests/python/test_weight_reader.py` (Requirement 9), `WEIGHT-READER TESTS: all passed`.
  - **tokenizer vocabulary test**: `tests/python/test_tokenizer_vocab.py` (Requirement 10), `TOKENIZER-VOCAB TESTS: all passed`.
  - **tokenizer merges test**: `tests/python/test_tokenizer_merges.py` (Requirement 11), `TOKENIZER-MERGES TESTS: all passed`.
  - **class agreement test**: `tests/python/test_class_tables.py` (Requirement 12), `CLASS-TABLES TESTS: all passed`.
  - **tokenizer reader test**: `tests/python/test_tokenizer_reader.py` (Requirement 13), `TOKENIZER-READER TESTS: all passed`.
  - **convert determinism test**: `tests/integration/convert-determinism.sh` (Requirement 14), `CONVERT-DETERMINISM TESTS: all passed`.
  - **convert interruption test**: `tests/integration/convert-interrupt.sh` (Requirement 14), `CONVERT-INTERRUPT TESTS: all passed`.
  - **documentation consistency test**: `tests/python/test_format_docs.py` (Requirement 15), `FORMAT-DOCS TESTS: all passed`.
  - **acceptance fixture test**: `tests/python/test_acceptance_fixture.py` (Requirement 16 criterion 5), `ACCEPTANCE-FIXTURE TESTS: all passed`.
  - **fixtures determinism test**: `tests/integration/fixtures-determinism.sh` (Requirement 16 criterion 7), `FIXTURES-DETERMINISM TESTS: all passed`.
  - **tokenizer fixture test**: `tests/python/test_tokenizer_fixture.py` (Requirement 17), `TOKENIZER-FIXTURE TESTS: all passed`.
  - **repo hygiene test**: `tests/integration/repo-hygiene.sh` (Requirement 19), `REPO-HYGIENE TESTS: all passed`.

## Requirements

### Requirement 1: System packages

**User Story:** As the developer, I want one script that checks and installs the system packages and asks before it uses sudo, so that a fresh Ubuntu 24.04 machine can build COBOTRON without me changing anything I did not agree to.

#### Acceptance Criteria

1. WHEN the Bootstrap_Script runs and the Ubuntu package database reports every Required_Package with status `install ok installed`, THE Bootstrap_Script SHALL print `BOOTSTRAP: all packages present` as its final line, exit with status 0, and leave sudo uninvoked.
2. WHEN the Bootstrap_Script runs, one or more Required_Packages are not installed and standard input is a terminal, THE Bootstrap_Script SHALL print the names of the missing packages in Required_Packages order, print the exact `apt-get install` command that lists only those packages, and then show a `[y/N]` confirmation prompt before it invokes sudo.
3. WHEN the user answers `y` or `Y` to the confirmation prompt, THE Bootstrap_Script SHALL run the printed `apt-get install` command with sudo for only the missing packages, check every Required_Package again, and then behave as in criteria 1 and 7 if every Required_Package is installed.
4. IF the user answers anything other than `y` or `Y` to the confirmation prompt, including an empty line or end of input, THEN THE Bootstrap_Script SHALL print the `apt-get install` command that the user can run manually, leave sudo uninvoked and the installed packages unchanged, and exit with status 1.
5. IF one or more Required_Packages are not installed and standard input is not a terminal, THEN THE Bootstrap_Script SHALL print the `apt-get install` command without prompting, leave sudo uninvoked, and exit with status 1.
6. IF `/etc/os-release` is absent, or its `ID` field is not `ubuntu`, or its `VERSION_ID` field is not `24.04`, THEN THE Bootstrap_Script SHALL print exactly one line that starts with `BOOTSTRAP: warning:` and names the detected `ID` and `VERSION_ID` (or says the file is absent), and continue with the package checks, so that the exit status depends only on criteria 1 to 5 and 8.
7. WHEN the Bootstrap_Script finds every Required_Package installed, THE Bootstrap_Script SHALL print, before the final `BOOTSTRAP: all packages present` line, one line with the version reported by `cobc --version`, one line with the installed package version of `libopenblas-dev`, and one line with the version reported by `python3.12 --version`.
8. IF sudo or `apt-get install` exits with a non-zero status, or any Required_Package is still not installed after the installation, THEN THE Bootstrap_Script SHALL print the names of the packages that are still missing, leave out the `BOOTSTRAP: all packages present` line, and exit with a non-zero status.
9. WHEN `make bootstrap` runs, THE Build_System SHALL run the Bootstrap_Script with the caller's standard input, print the Bootstrap_Script output unchanged, and exit with status 0 if the Bootstrap_Script exits with status 0, or with a non-zero status otherwise.

### Requirement 2: Toolchain smoke test

**User Story:** As the developer, I want proof that cobc compiles free-format COBOL and links OpenBLAS with the flags from `tech.md`, so that later milestones do not discover a broken toolchain.

#### Acceptance Criteria

1. WHEN `make toolchain-check` runs, THE Build_System SHALL compile the Toolchain_Test with `cobc -x -free -fstatic-call` and `-lopenblas` into `build/test-toolchain`, with no C source file among the compiler inputs, then run `build/test-toolchain` and exit with the Toolchain_Test's exit status.
2. WHEN the Toolchain_Test runs, THE Toolchain_Test SHALL call `sgemv_` through the Fortran interface, with every argument BY REFERENCE, to compute `y = alpha * A * x + beta * y`. The inputs SHALL meet all of these conditions:
   - A is a fixed row-major matrix with M rows and K columns, where M is not equal to K and both are at least 2.
   - alpha is not 1.
   - beta is not 0.
   - y holds non-zero values before the call.
   - Every input, product and partial sum is exactly representable in float32.
   - The M expected output values are written as literals in the Toolchain_Test source.
3. WHEN all M output elements of the Toolchain_Test equal their expected values exactly, THE Toolchain_Test SHALL print `TOOLCHAIN TESTS: all passed` as its final line and exit with status 0. This SHALL hold both when standard output is a terminal and when it is a pipe.
4. IF any output element of the Toolchain_Test differs from its expected value, THEN THE Toolchain_Test SHALL print one line for each differing element with the 1-based index, the expected value and the actual value. It SHALL then exit with a non-zero status and SHALL NOT print `TOOLCHAIN TESTS: all passed`.
5. IF compiling or linking the Toolchain_Test fails during `make toolchain-check`, THEN THE Build_System SHALL print the cobc diagnostics and exit with a non-zero status without running `build/test-toolchain`.
6. WHEN the Toolchain_Test runs with `OPENBLAS_NUM_THREADS` set to 1 and again with it set to 4, THE Toolchain_Test SHALL print `TOOLCHAIN TESTS: all passed` as its final line and exit with status 0 under both settings.

### Requirement 3: Python environment

**User Story:** As the developer, I want a Python environment with exact pinned versions and the CPU build of torch, so that the reference numbers are reproducible.

#### Acceptance Criteria

1. WHEN `make venv` runs and `.venv/` does not exist, THE Build_System SHALL create the Venv with the `python3.12` interpreter, install every package from Pinned_Requirements with torch taken from the PyTorch CPU wheel index, then run `make venv-check` and exit with status 0 only if `make venv-check` prints `VENV CHECK: ok`.
2. THE Pinned_Requirements SHALL give an exact `==` version for every package installed into the Venv, including transitive dependencies, with one package per line. The package set that `make venv-check` reads from the Venv, excluding `pip`, SHALL equal the package set in Pinned_Requirements by name and version.
3. WHEN `make venv` runs, `.venv/` exists and `make venv-check` passes, THE Build_System SHALL skip package installation, print `VENV: up to date` and exit with status 0, leaving the Venv's installed package list (names and versions) the same as before the run.
4. WHEN `make venv-check` runs, THE Build_System SHALL print the Venv Python version and the installed versions of torch, transformers, tokenizers, safetensors, numpy and ruff. It SHALL print `VENV CHECK: ok` and exit with status 0 if all of the following hold: the Venv Python version is 3.12.x, every package in Pinned_Requirements is installed at its pinned version (a `+cpu` local version label on torch counts as equal), no installed package other than `pip` is missing from Pinned_Requirements, and the installed torch build reports no CUDA build version.
5. IF `.venv/` does not exist, the Venv Python version is not 3.12.x, the installed torch build reports a CUDA build version, or any package is missing, unpinned or at a version other than its pinned one, THEN `make venv-check` SHALL print one line per mismatch, print `VENV CHECK: FAILED` and exit with a non-zero status. Each mismatch line SHALL name the package, its pinned version and its installed version, with `missing` or `not pinned` where one of the two is absent.
6. IF `make venv` runs, `.venv/` exists and `make venv-check` fails, THEN THE Build_System SHALL print the mismatches and install the Pinned_Requirements versions into the existing Venv. It SHALL also uninstall every package absent from Pinned_Requirements other than `pip`. If every installation and uninstallation step succeeds, it SHALL then run `make venv-check` again and exit with that run's status.
7. IF the `python3.12` interpreter is not found, or any package installation step in `make venv` fails, THEN THE Build_System SHALL print an error naming the failed step and exit with a non-zero status. When `.venv/` did not exist before the run, the Build_System SHALL also remove the partially created `.venv/`.
8. IF uninstalling a package absent from Pinned_Requirements fails during the repair of criterion 6, THEN THE Build_System SHALL print an error naming the failed step and the package, and exit with a non-zero status at once, as for an installation failure under criterion 7, without running `make venv-check` again.

### Requirement 4: Python lint

**User Story:** As the developer, I want ruff over all Python code, so that the offline tools stay consistent.

#### Acceptance Criteria

1. WHEN `make lint` runs, THE Build_System SHALL run the Linter installed in the Venv in check mode and then in format-check mode over every `.py` file under `tools/` and `tests/python/`, including subdirectories, using the committed Linter configuration.
2. WHEN `make lint` runs, THE Build_System SHALL run both Linter modes with automatic fixing and reformatting disabled, so that every file under `tools/` and `tests/python/` has the same SHA-256 before and after the run.
3. WHEN both Linter modes report zero findings, THE Build_System SHALL print `LINT: ok` as its final line and exit with status 0.
4. IF either Linter mode reports one or more findings, THEN THE Build_System SHALL still run the other mode, print the Linter output naming each offending file, print one line naming each failing mode (check or format-check), omit the `LINT: ok` line, and exit with a non-zero status.
5. IF the Venv does not exist or the ruff version installed in the Venv differs from the version in Pinned_Requirements, THEN THE Build_System SHALL print the expected ruff version from Pinned_Requirements in both cases, followed by either the ruff version installed in the Venv or a line saying the Venv is missing, exit with a non-zero status, and run neither Linter mode.
6. THE Linter configuration SHALL be tracked by git, so that `git ls-files` lists it, and SHALL set the target Python version to 3.12, so that the Linter's show-settings output reports a target version of Python 3.12 for files under `tools/` and `tests/python/`.

### Requirement 5: Checkpoint download

**User Story:** As the developer, I want a download step that uses my HF token, falls back to the ungated mirror, and skips files that are already present and correct, so that a clean machine gets the checkpoint and this machine does not download it again.

#### Acceptance Criteria

1. WHEN `make download` runs and every Checkpoint file exists with the SHA-256 listed for it in the Checkpoint_Lock entries of one single source present in the Checkpoint_Lock, THE Downloader SHALL print `DOWNLOAD: checkpoint present, skipped` as its final line, exit with status 0, make no network request, and give the same line and exit status when run on a machine with no network access.
2. WHEN `make download` runs, one or more Checkpoint files are missing, the Checkpoint_Lock has a Primary_Source entry, and an HF_Token is available, THE Downloader SHALL download only the missing Checkpoint files from the Primary_Source at the repository revision recorded in the Checkpoint_Lock, authenticating with the HF_Token, where a non-empty `HF_TOKEN` environment variable takes precedence over `.hf_token` and an empty or whitespace-only value counts as no HF_Token.
3. IF no HF_Token is available, or the Primary_Source rejects the HF_Token, denies access to the gated repository, returns a network error, or sends no data for 60 seconds, THEN THE Downloader SHALL print one line that starts with `DOWNLOAD: primary source unavailable:` followed by the reason, and download the missing Checkpoint files from the Mirror_Source at the repository revision recorded in the Checkpoint_Lock.
4. WHEN a download finishes and every downloaded file has the SHA-256 listed in the Checkpoint_Lock entry for the source used, THE Downloader SHALL move the files into `models/Llama-3.2-1B-Instruct/`, print `DOWNLOAD: done (source: <repository id>)` as its final line and exit with status 0.
5. THE Downloader SHALL write downloads to a temporary directory under `models/`, move each file into `models/Llama-3.2-1B-Instruct/` only after the file's SHA-256 matches the Checkpoint_Lock, delete the temporary directory before exiting on success or failure, and delete temporary directories left by earlier interrupted runs when it starts, so that after any run, including one stopped with Ctrl-C, `models/Llama-3.2-1B-Instruct/` holds no partially written file.
6. IF a Checkpoint file is present and its SHA-256 matches no Checkpoint_Lock entry for that file name, or the present Checkpoint files do not all match the Checkpoint_Lock entries of one single source present in the Checkpoint_Lock, THEN THE Downloader SHALL print each offending file name with its actual hash and the expected hash for each source, exit with a non-zero status before any network request, and leave every existing file unmodified.
7. IF both the Primary_Source and the Mirror_Source fail in any of the ways listed in criterion 3, THEN THE Downloader SHALL print one line per source that starts with `DOWNLOAD: error:` and names the repository id and the reason, exit with a non-zero status, and leave every existing Checkpoint file unmodified.
8. WHEN `make download` runs with an HF_Token, THE Downloader SHALL keep the HF_Token value out of standard output, standard error and every file the Downloader writes, so that a search for a known test token value in that output and those files finds no match.
9. IF the Checkpoint files already present match the Checkpoint_Lock entries of only one source present in the Checkpoint_Lock, THEN THE Downloader SHALL download the missing Checkpoint files from that source only, skip the fallback in criterion 3, and exit with a non-zero status after printing a `DOWNLOAD: error:` line if that source fails.
10. IF a downloaded file's SHA-256 differs from the Checkpoint_Lock entry for the source used, THEN THE Downloader SHALL print the file name with the expected and actual hashes, keep that file out of `models/Llama-3.2-1B-Instruct/`, and exit with a non-zero status without trying the other source.
11. IF the Checkpoint_Lock has no Primary_Source entry and one or more Checkpoint files are missing, THEN THE Downloader SHALL make no request to the Primary_Source, print `DOWNLOAD: primary source unavailable: not in checkpoint lock`, and download the missing Checkpoint files from the Mirror_Source at the repository revision recorded in the Checkpoint_Lock. If the Mirror_Source then fails in any of the ways listed in criterion 3, the Downloader SHALL print one `DOWNLOAD: error:` line naming the Mirror_Source repository id and the reason, exit with a non-zero status, and leave every existing Checkpoint file unmodified.
12. THE Checkpoint_Lock SHALL always contain the Mirror_Source entry, and SHALL contain the Primary_Source entry only if the lock was created with an HF_Token that has access to the gated repository. IF no such HF_Token is available when the Checkpoint_Lock is created, THEN only the Mirror_Source SHALL be locked.

### Requirement 6: Configuration check

**User Story:** As the developer, I want the checkpoint's `config.json` compared with the constants in `tech.md` and a loud failure on any difference, so that COBOL can treat those constants as fixed.

#### Acceptance Criteria

1. WHEN `make check-config` runs, THE Config_Checker SHALL read `config.json` from the Checkpoint, or from the file named by the make variable `CONFIG` if that variable is set, and print one line per Architecture_Constant. Each line SHALL contain the constant name, the `config.json` field it is compared with (for example `num_key_value_heads`, or `rope_scaling.rope_type` for the RoPE scaling type), the expected value, the actual value, and either `ok` or `MISMATCH`.
2. THE Config_Checker SHALL count a field as matching only under these rules. Numbers match by exact numeric equality with no tolerance, so `500000` matches `500000.0` and `1e-05` matches `1e-5`. Strings match exactly, including case. Booleans match only a JSON boolean, so `1` does not match `true`.
3. THE Config_Checker SHALL check the RoPE scaling parameters `rope_scaling.factor` 32.0, `rope_scaling.low_freq_factor` 1.0, `rope_scaling.high_freq_factor` 4.0 and `rope_scaling.original_max_position_embeddings` 8192 under the rules of criterion 2, and print one line for each in the format of criterion 1.
4. THE Config_Checker SHALL check the special token ids from the Architecture_Constants as follows, and print one line per check in the format of criterion 1. THE Config_Checker SHALL read `generation_config.json` from the Checkpoint, or from the file named by its `--generation-config` option if that option is given, in the same way as `--tokenizer` names `tokenizer.json`.
   - `config.json` `bos_token_id` equals 128000.
   - `config.json` `eos_token_id`, whether a single id or a list, contains 128009.
   - `generation_config.json` `eos_token_id` is exactly the list `[128001, 128008, 128009]` (same order, no other ids; a scalar does not match).
   - In the Checkpoint `tokenizer.json` `added_tokens`, ids 128000, 128001, 128006, 128007 and 128009 have the texts `<|begin_of_text|>`, `<|end_of_text|>`, `<|start_header_id|>`, `<|end_header_id|>` and `<|eot_id|>`.
5. WHEN every check in criteria 1 to 4 matches, THE Config_Checker SHALL print `CONFIG CHECK: all constants match` as its final line and exit with status 0.
6. IF any check in criteria 1 to 4 does not match, a compared field is absent, or `config.json`, `tokenizer.json` or `generation_config.json` is missing or is not valid JSON, THEN THE Config_Checker SHALL:
   - finish every check, so that every failing field gets its own `MISMATCH` line in the format of criterion 1, also when several fields fail;
   - print `CONFIG CHECK: FAILED`, followed by one line per failure that gives the field name, the expected value, and the actual value or the word `absent` (for a missing or invalid file, the line gives the file path and the reason);
   - exit with a non-zero status, with no Python traceback in its output.
7. THE Architecture_Constants, including the RoPE scaling parameters of criterion 3, SHALL be defined once, in one Python module under `tools/`. The Config_Checker, the Converters and the Fixture_Generator SHALL import their values from that module. The check is `grep -rlE '128256|500000|128006' tools/`, which SHALL list only that module.
8. IF the Config_Checker fails during `make convert`, THEN THE Build_System SHALL exit with a non-zero status before either Converter starts, and leave the Weight_File and the Tokenizer_File with the SHA-256 they had before the run, or still absent if they were absent.
9. WHEN the config check test runs, THE config check test SHALL run the Config_Checker on mutated copies of `config.json`: one copy per checked field with that field changed, one per checked field with that field removed, and one copy that is not valid JSON. It SHALL confirm that each run exits with a non-zero status and names the mutated field, and that the unmodified Checkpoint passes. It SHALL then print `CONFIG-CHECK TESTS: all passed` and exit with status 0.

### Requirement 7: Weight file layout

**User Story:** As the developer, I want one flat little-endian file with a fixed-size header and a fixed-size tensor directory, so that COBOL can mmap the file and find every tensor with integer arithmetic and no JSON parser.

#### Acceptance Criteria

1. THE Weight_Converter SHALL write the Weight_File in this order: the Weight_Header at offset 0, then the Tensor_Directory, then the tensor data. The Weight_Header size SHALL be a multiple of 64 bytes and at most 4096 bytes. The Tensor_Directory offset SHALL equal the Weight_Header size. The data offset SHALL be a multiple of 64 and at least the Tensor_Directory offset plus the tensor count times the Tensor_Directory entry size. Every multi-byte value SHALL be stored little-endian.
2. THE Weight_Header SHALL contain these fields at offsets and sizes documented in the Format_Docs: an 8-byte magic sequence that is the same in every Weight_File, a format version, the Weight_Header size, the Tensor_Directory offset, the Tensor_Directory entry size, the tensor count (146), the data offset, the total file size, a data type code for float32, a tied-embeddings flag (1 for tied, 0 for untied), and every Architecture_Constant. The RoPE scaling type SHALL be stored as a documented integer code.
3. THE Weight_Header SHALL store each field in one of four types. Every offset, size, length and count SHALL be an unsigned 64-bit integer. Every other integer field SHALL be a signed 32-bit two's-complement integer with a value from 0 to 2,147,483,647. RMSNorm epsilon, RoPE theta and each floating-point RoPE scaling parameter in `config.json` SHALL be IEEE 754 binary64 values, bit-equal to the value Python's `json` module parses from `config.json`. The integer RoPE scaling parameter `original_max_position_embeddings` SHALL be a signed 32-bit integer. Each field SHALL start at an offset that is a multiple of its own size. Every byte of the Weight_Header that belongs to no documented field SHALL be zero.
4. THE Weight_Header SHALL contain the SHA-256 of the source `model.safetensors` as 32 raw bytes, equal to the digest that `sha256sum` prints for that file.
5. THE Weight_Header SHALL contain the Header_Checksum as an unsigned 64-bit integer. The Header_Checksum SHALL be computed over the Weight_Header bytes, with both the Header_Checksum field and the Payload_Checksum field read as zero, followed by all Tensor_Directory bytes. The algorithm SHALL be documented in the Format_Docs and use only operations on unsigned integers of at most 64 bits, and every intermediate value SHALL be less than 2^63, so that no step depends on overflow behaviour and GnuCOBOL can compute it. Two outcomes SHALL hold. Recomputing the Header_Checksum from the Format_Docs description SHALL give the stored value. Changing any single byte in the covered range outside the two checksum fields SHALL change the result.
6. THE Tensor_Directory SHALL contain one entry per tensor. Every entry SHALL have the same size, which SHALL be a multiple of 8 and at most 256 bytes. Each entry SHALL hold five fields, each starting at an offset that is a multiple of its own size:
   - a name field of at least 32 bytes, holding printable ASCII (0x21 to 0x7E), padded with NUL bytes, with at least one NUL after the name;
   - the number of dimensions, as a signed 32-bit integer with value 1 or 2;
   - 4 dimension slots, each an unsigned 64-bit integer, with every unused slot zero;
   - the byte offset of the tensor data from the start of the file, as an unsigned 64-bit integer;
   - the byte length of the tensor data, as an unsigned 64-bit integer.
7. THE Weight_Converter SHALL place the data of each tensor at an offset that is a multiple of 64 bytes, and every padding byte SHALL be zero. Padding bytes are the bytes between the end of the Tensor_Directory and the data offset, and between the end of one tensor's data and the start of the next.
8. FOR ALL pairs of tensors in the Tensor_Directory, THE Weight_File SHALL keep the following true (invariant):
   - Data ranges do not overlap.
   - Directory order is Canonical_Order, and offsets increase strictly in that order.
   - The first tensor's offset is at least the data offset.
   - The end of the last tensor's data equals the total file size field.
   - The total file size field equals the file size that `stat` reports, which for the M1 Checkpoint exceeds 4,294,967,296 bytes.
9. FOR ALL tensors in the Tensor_Directory, THE byte length SHALL equal 4 times the product of the used dimension slots (invariant).
10. WHEN the weight layout test runs under `make test` against the Weight_File that `make convert` produced, THE weight layout test SHALL check criteria 1 to 9 and criterion 12 of this requirement, including a full recomputation of the Payload_Checksum. If every check holds, the test SHALL print `WEIGHT-LAYOUT TESTS: all passed` as its final line and exit with status 0.
11. IF any check of the weight layout test fails, THEN THE weight layout test SHALL print the criterion number, the name of the Weight_Header field or tensor involved, and the expected and actual values, and exit with a non-zero status.
12. THE Weight_Header SHALL contain the Payload_Checksum as 32 raw bytes, equal to the digest that `sha256sum` prints for the Weight_File byte range from the data offset to the end of the file, padding bytes included.
13. WHEN the Weight_Loader of a later milestone starts, THE Weight_Loader SHALL verify the Header_Checksum and SHALL NOT read the whole tensor payload to verify the Payload_Checksum, because on the stock compiler that read would take over an hour. The Payload_Checksum exists for offline verification by the Weight_Reader and the tests.

### Requirement 8: Weight conversion content

**User Story:** As the developer, I want the converted tensors to hold exactly the values transformers computes with in float32, in a fixed order and with fixed names, so that the COBOL math and the oracle start from the same numbers.

#### Acceptance Criteria

1. THE Weight_Converter SHALL write exactly 146 tensors in Canonical_Order. Each output name SHALL come from one `model.safetensors` source tensor, with `<i>` being the layer number 0 to 15 written in decimal without leading zeros: `tok_embeddings` from `model.embed_tokens.weight`; `layer.<i>.attn_norm` from `model.layers.<i>.input_layernorm.weight`; `layer.<i>.wq`, `layer.<i>.wk`, `layer.<i>.wv` and `layer.<i>.wo` from `model.layers.<i>.self_attn.q_proj.weight`, `.k_proj.weight`, `.v_proj.weight` and `.o_proj.weight`; `layer.<i>.ffn_norm` from `model.layers.<i>.post_attention_layernorm.weight`; `layer.<i>.w1`, `layer.<i>.w3` and `layer.<i>.w2` from `model.layers.<i>.mlp.gate_proj.weight`, `.up_proj.weight` and `.down_proj.weight`; and `norm` from `model.norm.weight`.
2. THE Weight_Converter SHALL store each tensor in its Hugging Face shape and row-major element order, without transposing and without permuting the rows of wq and wk. The stored shapes, derived from the Architecture_Constants, SHALL be: `tok_embeddings` [128256, 2048]; every `attn_norm`, every `ffn_norm` and `norm` [2048]; `wq` and `wo` [2048, 2048]; `wk` and `wv` [512, 2048]; `w1` and `w3` [8192, 2048]; `w2` [2048, 8192].
3. FOR ALL 146 tensors in the Weight_File, THE 32-bit pattern of every stored float32 element SHALL equal the 32-bit pattern of the element at the same row-major index of the matching `model.safetensors` source tensor converted with `torch.Tensor.float()` (round-trip property).
4. THE Weight_Converter SHALL store the token embedding once, as `tok_embeddings`, set the tied-embeddings flag in the Weight_Header to 1, and write no tensor for the output projection.
5. IF `model.safetensors` contains a tensor name outside the 146 source names of criterion 1 (including `lm_head.weight`), lacks any of those 146 source names, holds a tensor whose shape differs from criterion 2 or whose dtype is not bfloat16, or the total element count of the expected tensors differs from 1,235,814,400, THEN THE Weight_Converter SHALL print every offending tensor name with its expected and actual shape or dtype, exit with a non-zero status, create no new Weight_File and no temporary output file, and leave any existing Weight_File byte-identical.
6. WHEN the Weight_Converter finishes writing the Weight_File, THE Weight_Converter SHALL print one line containing the tensor count 146, the total element count 1235814400, the Weight_File size in bytes, and the SHA-256 of the Weight_File, all as plain decimal or lowercase hex without separators, and exit with status 0. The printed size SHALL equal the file's size on disk, and the printed hash SHALL equal what `sha256sum` reports for the Weight_File.
7. WHEN the weight content test in the M1_Test_Suite runs against a Weight_File and `model.safetensors`, THE weight content test SHALL check the tensor names and order (criterion 1), the shapes (criterion 2), every element's bit pattern for all 146 tensors (criterion 3) and the tied-embeddings flag (criterion 4), then print `WEIGHT-CONTENT TESTS: all passed` as its final line and exit with status 0 if every check holds.
8. IF the weight content test finds a name, order, shape or flag mismatch, or a tensor with a differing element, THEN THE weight content test SHALL print the tensor name and the check that failed, plus, for element mismatches, the first differing row-major index and the expected and actual 32-bit patterns in hex, and exit with a non-zero status.

### Requirement 9: Weight file reader and inspector

**User Story:** As the developer, I want a Python reader and a text dump of the weight file, so that tests can check the converter and I can look at the file without a hex editor.

#### Acceptance Criteria

1. WHEN the Weight_Reader opens a Weight_File, THE Weight_Reader SHALL memory-map the file read-only and return the Weight_Header fields, the Tensor_Directory entries in file order, and one little-endian float32 numpy view per tensor whose shape equals the dimensions in that tensor's Tensor_Directory entry.
2. THE Weight_Reader SHALL return every tensor view as read-only, so that assigning to any element raises an error, and the SHA-256 of the Weight_File SHALL be the same before and after the Weight_Reader opens it and reads every tensor view.
3. IF the magic, the format version, the Weight_Header size, the float32 data type code, the total file size field compared with the actual file size, the Header_Checksum, the tensor count of 146, any Architecture_Constant stored in the Weight_Header compared with the Architecture_Constants module, any Tensor_Directory invariant from Requirement 7 (64-byte alignment, Canonical_Order, non-overlap, data inside the file, byte length equal to 4 times the product of the dimensions), or the Payload_Checksum (unless skipped under criterion 10) does not hold, THEN THE Weight_Reader SHALL raise an error that names the failed check and SHALL return no Weight_Header fields and no tensor views.
4. FOR ALL Weight_Header field values and Tensor_Directory entries produced by the Weight_Converter, writing them and then reading them with the Weight_Reader SHALL return equal values, with binary64 fields equal bit for bit and the source SHA-256 and the Payload_Checksum equal byte for byte (round-trip property).
5. WHEN the weight reader test runs, THE weight reader test SHALL, for each check listed in criterion 3, open a Weight_File in which that check fails and every check before it in the order of criterion 8 passes, and confirm that the raised error names that check. It SHALL also open one Weight_File in which two checks fail and confirm that the raised error names the one that comes first in the order of criterion 8. The corruption cases SHALL cover both checksums: a single byte changed in the Weight_Header or Tensor_Directory outside the checksum fields SHALL be reported as the Header_Checksum check, and a single byte flipped in the tensor data region SHALL be reported as the Payload_Checksum check. It SHALL leave `models/cobotron/weights.bin` unmodified, then print `WEIGHT-READER TESTS: all passed` as its final line and exit with status 0.
6. WHEN `make inspect-weights` runs on a valid Weight_File, THE Weight_Inspector SHALL print every Weight_Header field on its own line as name and value, with binary64 values in the shortest decimal form that reads back to the same binary64 value and the source SHA-256 as 64 lowercase hexadecimal digits. It SHALL then print exactly 146 tensor lines, each with index 0 to 145, name, shape, offset and byte length in decimal, with `norm` on the last line, and exit with status 0.
7. IF the Weight_File is absent or the Weight_Reader raises an error, THEN THE Weight_Inspector SHALL print the file path and the reason, or the name of the failed check, on one line, print no tensor lines, and exit with a non-zero status.
8. THE Weight_Reader SHALL run the checks of criterion 3 in one fixed order, with the Payload_Checksum check last, and `docs/weight-format.md` SHALL list that order.
9. WHEN more than one check of criterion 3 fails for a Weight_File, THE Weight_Reader SHALL name in its error the first failing check in the order of criterion 8.
10. THE Weight_Reader SHALL verify the Payload_Checksum by default and SHALL accept an explicit option to skip that one check, because the check reads the whole 4.9 GB tensor data region. WHERE the skip option is given, THE Weight_Reader SHALL run every other check of criterion 3 in the order of criterion 8. The Weight_Inspector and the test drivers that need only Weight_Header or Tensor_Directory data may use the skip option.
11. WHEN `make test` runs, THE weight layout test or the weight content test SHALL open the Weight_File with the Payload_Checksum check enabled at least once, so that every `make test` run verifies the Payload_Checksum.

### Requirement 10: Tokenizer file vocabulary and lookup

**User Story:** As the developer, I want the vocabulary as raw bytes with tables that support lookup by id and by binary search on bytes, so that the COBOL tokenizer works on bytes and needs no JSON or hash maps.

#### Acceptance Criteria

1. THE Tokenizer_Converter SHALL write the Tokenizer_File as a fixed-size header at offset 0 followed by sections. Every multi-byte value SHALL be little-endian, every integer field SHALL be an unsigned 32-bit or 64-bit integer, and every offset and length SHALL be a 64-bit unsigned integer counted in bytes from the start of the file.
2. THE Tokenizer_File header SHALL contain a magic byte sequence, a format version, the header size, the total file size, the total token count (128256), the Regular_Token count (128000), the merge count, the maximum Token_Bytes length over all ids, the special token ids from the Architecture_Constants, the `ignore_merges` flag stored as 1 when `tokenizer.json` sets it to true and 0 otherwise, and the offset and length of every section.
3. THE Tokenizer_File SHALL contain an id table with exactly 128256 entries, one for each token id from 0 to 128255 in id order. Each entry SHALL hold the offset and length of that id's bytes in the byte section, with a length of at least 1 byte and a range that lies entirely inside the byte section. The entries for ids 128000 to 128255 SHALL point to the literal text of the matching Special_Token as UTF-8 bytes.
4. FOR ALL Regular_Tokens, THE Token_Bytes in the Tokenizer_File, mapped through the GPT-2 byte-to-unicode table, SHALL equal the token string in `tokenizer.json` (round-trip property).
5. THE Sorted_Index SHALL contain exactly 128000 entries and hold every Regular_Token id exactly once. The Token_Bytes of consecutive entries SHALL be strictly increasing under unsigned byte-wise comparison, and FOR ALL Regular_Tokens a binary search of the Sorted_Index for that token's Token_Bytes SHALL return that token's id (invariant).
6. THE Tokenizer_File SHALL contain a byte table with exactly 256 entries. FOR ALL byte values b from 0 to 255, entry b SHALL be the id of the Regular_Token whose Token_Bytes is exactly the single byte b (invariant).
7. IF two Regular_Tokens have equal Token_Bytes, OR some byte value has no single-byte Regular_Token, OR the `model.vocab` ids are not exactly 0 to 127999 each used once, OR the `added_tokens` ids are not exactly 128000 to 128255 each used once, OR a token string contains a character that is not in the GPT-2 byte-to-unicode table, OR a token has empty bytes, THEN THE Tokenizer_Converter SHALL print each affected id or byte value with the failed check, exit with a non-zero status, and leave the final Tokenizer_File path as it was before the run (no file created, and any existing file byte-identical).
8. WHEN the Tokenizer_Converter finishes writing the Tokenizer_File, THE Tokenizer_Converter SHALL print the Regular_Token count, the Special_Token count, the Sorted_Index entry count, the maximum Token_Bytes length and the file size in bytes, and the three counts SHALL be 128000, 256 and 128000.
9. WHEN the tokenizer vocabulary test runs under `make test`, THE tokenizer vocabulary test SHALL use the Tokenizer_Reader to check criteria 3 to 6 over all 128256 ids and all 256 byte values, and run the Tokenizer_Converter on altered copies of `tokenizer.json` for each condition in criterion 7. IF every check passes, THEN it SHALL print `TOKENIZER-VOCAB TESTS: all passed` as its final line and exit with status 0. IF any check fails, THEN it SHALL print the failed check and the first offending id or byte value, and exit with a non-zero status.

### Requirement 11: Tokenizer file merges, special tokens and pipeline settings

**User Story:** As the developer, I want the merge ranks, the special tokens and the pipeline settings in the tokenizer file, so that a hand-written BPE in COBOL can reproduce Hugging Face id for id.

#### Acceptance Criteria

1. THE Merge_Table SHALL contain exactly one entry per merge in the `tokenizer.json` merge list, so that its entry count equals the length of that list and the merge count in the Tokenizer_File header. This SHALL hold whether a merge is written as one space-separated string or as a two-element list.
2. THE Merge_Table SHALL give each entry a rank equal to the merge's zero-based position in the `tokenizer.json` merge list, so that the ranks are exactly the integers 0 to merge count minus 1, each used once (invariant).
3. THE Merge_Table SHALL order its entries strictly increasing by (left id, right id), comparing left ids first and right ids second as unsigned integers (invariant).
4. FOR ALL Merge_Table entries, THE Token_Bytes of the left id followed by the Token_Bytes of the right id SHALL equal the Token_Bytes of the result id, and the left, right and result ids SHALL all be Regular_Token ids (invariant).
5. THE Tokenizer_File SHALL contain exactly 256 Special_Token entries in increasing id order, one for each id from 128000 to 128255. Each entry SHALL hold the Special_Token's literal text as UTF-8 bytes, byte-identical to its `content` in `tokenizer.json` `added_tokens`. The entries for 128000, 128001, 128006, 128007 and 128009 SHALL have the texts `<|begin_of_text|>`, `<|end_of_text|>`, `<|start_header_id|>`, `<|end_header_id|>` and `<|eot_id|>`.
6. THE Tokenizer_File SHALL contain the Pretokenizer_Regex as UTF-8 bytes that are byte-identical to the pattern string of the `Split` step in `tokenizer.json`. The Format_Docs SHALL record the expected Llama 3 pattern.
7. IF `tokenizer.json` does not have the expected Llama 3 configuration, THEN THE Tokenizer_Converter SHALL print each differing setting with its expected and actual values and exit with a non-zero status. The expected configuration is all of the following:
   - The normalizer is null.
   - The pre-tokenizer is a sequence of exactly two steps. The first is `Split` with the expected Pretokenizer_Regex, behaviour `Isolated` and invert false. The second is `ByteLevel` with add_prefix_space false and use_regex false.
   - The decoder type is `ByteLevel`.
   - The model type is `BPE`, with ignore_merges true and byte_fallback false.
   - The model has no dropout, unk_token, continuing_subword_prefix or end_of_word_suffix.
8. IF any of the following holds for a merge in `tokenizer.json`, THEN THE Tokenizer_Converter SHALL print the merge's zero-based position and text and exit with a non-zero status:
   - The merge does not split into exactly two parts.
   - The left or right part is not a Regular_Token.
   - The concatenation of the two parts is not a Regular_Token.
   - The (left, right) pair appears more than once.
9. IF any of the following holds for `tokenizer.json` `added_tokens`, THEN THE Tokenizer_Converter SHALL print each offending id and exit with a non-zero status:
   - The ids are not exactly 128000 to 128255.
   - A Special_Token text equals the token string of a Regular_Token.
   - A Special_Token has `special` other than true, or has lstrip, rstrip, single_word or normalized other than false.
10. IF the Tokenizer_Converter exits with a non-zero status under criterion 7, 8 or 9, THEN THE Tokenizer_Converter SHALL leave no Tokenizer_File and no temporary file in the destination directory, and SHALL leave any Tokenizer_File already there byte-identical to its state before the run.
11. WHEN the Tokenizer_Converter finishes successfully, THE Tokenizer_Converter SHALL print the merge count, the Special_Token count (256), the Pretokenizer_Regex length in bytes, and the SHA-256 of the Tokenizer_File, then exit with status 0.
12. WHEN the tokenizer merges test runs, THE tokenizer merges test SHALL read the Tokenizer_File with the Tokenizer_Reader, read the merge list from the Checkpoint `tokenizer.json`, and check every Merge_Table entry against these three invariants:
   - the rank invariant of criterion 2: the ranks are exactly the integers 0 to merge count minus 1, each used once, and each entry's rank equals the zero-based position of its (left, right) pair in the `tokenizer.json` merge list;
   - the sort-order invariant of criterion 3: the entries are strictly increasing by (left id, right id);
   - the concatenation invariant of criterion 4: the Token_Bytes of the left id followed by the Token_Bytes of the right id equal the Token_Bytes of the result id, and the left, right and result ids are all Regular_Token ids.

   If all three invariants hold for every entry and the defect checks of criterion 14 pass, the tokenizer merges test SHALL print `TOKENIZER-MERGES TESTS: all passed` as its final line and exit with status 0.
13. IF any invariant of criterion 12 fails for the Tokenizer_File, THEN THE tokenizer merges test SHALL print the name of the failed invariant and, for the first Merge_Table entry that breaks it, the entry's Merge_Table position, its rank, and its left, right and result ids, each with its Token_Bytes as two lowercase hex digits per byte. It SHALL then exit with a non-zero status without printing `TOKENIZER-MERGES TESTS: all passed`.
14. WHEN the tokenizer merges test runs, THE tokenizer merges test SHALL also run each of the three checks of criterion 12 on its own in-memory copy of the Merge_Table that holds one deliberate defect, leaving the Tokenizer_File unmodified:
   - for the rank check, the ranks of two entries swapped;
   - for the sort-order check, two adjacent entries swapped;
   - for the concatenation check, the result id of one entry replaced by a different Regular_Token id.

   The tokenizer merges test SHALL exit with a non-zero status, before printing `TOKENIZER-MERGES TESTS: all passed`, unless each defect is reported by its matching check.

### Requirement 12: Character class tables

**User Story:** As the developer, I want the Unicode character classes of the pretokenizer regex as range tables in the tokenizer file, so that a hand-written pretokenizer in COBOL can classify any code point with a binary search.

#### Acceptance Criteria

1. THE Tokenizer_File SHALL contain exactly three Class_Tables for the character classes used by the Pretokenizer_Regex: letters (`\p{L}`), numbers (`\p{N}`) and whitespace (`\s`). Each Class_Table SHALL be stored as a range count followed by that many ranges, and each range SHALL be an inclusive start code point and an inclusive end code point.
2. THE Tokenizer_File SHALL contain the eight Contraction_Letter_Sets in the same range form, one for each distinct letter in the Pretokenizer_Regex contraction alternatives: `d`, `e`, `l`, `m`, `r`, `s`, `t` and `v`. Each Contraction_Letter_Set SHALL hold every code point that the Pretokenizer_Regex matches case-insensitively for that letter, and SHALL contain at least the ASCII lowercase and uppercase forms of the letter.
3. FOR ALL Class_Tables and Contraction_Letter_Sets, THE ranges SHALL be sorted by ascending start code point, each start SHALL be less than or equal to its end, each start SHALL be greater than the previous range's end plus 1, and every code point in every range SHALL be a Unicode_Scalar_Value. In addition, the letters, numbers and whitespace Class_Tables SHALL share no code point (invariant).
4. FOR ALL 1,112,064 Unicode_Scalar_Values, membership in each Class_Table SHALL equal the membership observed by pre-tokenizing that class's probe strings with the pre-tokenizer of the pinned Hugging Face `tokenizers` package, loaded from the Checkpoint `tokenizer.json`. The probe strings for each class SHALL be documented in the Format_Docs. FOR ALL 1,112,064 Unicode_Scalar_Values, membership in each Contraction_Letter_Set SHALL equal the matches of that letter's single contraction alternative, taken from the Pretokenizer_Regex with its case-insensitivity, in the regex engine of the pinned `tokenizers` package, and the unions of the Contraction_Letter_Sets over each contraction alternative SHALL agree with the contraction pretokens produced by the loaded pre-tokenizer. The class agreement test that `make test` runs SHALL check this (model-based property).
5. IF the class agreement test finds one or more disagreements, THEN THE class agreement test SHALL print one line for each of the first 20 disagreements, giving the code point as `U+` followed by at least four uppercase hex digits, the class name, the Tokenizer_File membership and the `tokenizers` membership. It SHALL then print the total disagreement count and exit with a non-zero status.
6. WHEN the class agreement test has checked every Unicode_Scalar_Value against all eleven tables (three Class_Tables and eight Contraction_Letter_Sets) and found no disagreement, THE class agreement test SHALL print `CLASS-TABLES TESTS: all passed` as its final line and exit with status 0.
7. WHEN the class agreement test runs, THE class agreement test SHALL also check an in-memory copy of the whitespace Class_Table with U+0020 removed. It SHALL fail with a non-zero status, before printing the pass line, unless that check reports a disagreement at U+0020.

### Requirement 13: Tokenizer file reader and inspector

**User Story:** As the developer, I want a Python reader and a text dump of the tokenizer file, so that tests can check the converter and I can inspect the file.

#### Acceptance Criteria

1. WHEN the Tokenizer_Reader opens a valid Tokenizer_File, THE Tokenizer_Reader SHALL return all of the following without modifying the file:
   - the header fields
   - the Token_Bytes for every id from 0 to 128255
   - the Sorted_Index
   - the 256-entry byte table
   - the Merge_Table
   - every Special_Token with its id
   - the Pretokenizer_Regex
   - the Class_Tables and the Contraction_Letter_Sets

   "Without modifying the file" means the file's SHA-256 before opening equals its SHA-256 after closing.
2. IF any of the following checks fails, THEN THE Tokenizer_Reader SHALL raise an error that names the failed check and the affected section, and return no data:
   - the magic matches
   - the format version is supported
   - the total file size in the header equals the size of the file on disk
   - every section's offset plus length is no greater than the total file size
   - no two sections overlap
   - every section's entry count matches the header: 128256 Token_Bytes entries, 128000 Sorted_Index entries, 256 byte table entries, the header merge count of Merge_Table entries, and 256 Special_Tokens
3. WHEN the Checkpoint `tokenizer.json` is converted by the Tokenizer_Converter and the result is read by the Tokenizer_Reader, THE Tokenizer_Reader result SHALL match `tokenizer.json` in all of the following (round-trip property):
   - for every Regular_Token id, the Token_Bytes mapped through the GPT-2 byte-to-unicode table equal the `tokenizer.json` token string
   - for every Special_Token id, the literal text equals the `tokenizer.json` content
   - the Merge_Table entries, ordered by rank, give the `tokenizer.json` merge list pair for pair
   - the `ignore_merges` flag equals the `tokenizer.json` value
   - the Pretokenizer_Regex equals the `tokenizer.json` pattern byte for byte
4. WHEN `make inspect-tokenizer` runs and the Tokenizer_File passes every check in criterion 2, THE Tokenizer_Inspector SHALL print all of the following, then exit with status 0:
   - every header field by name with its value
   - the entry count of every section
   - the first five Sorted_Index entries, each with its position, its id and its Token_Bytes as two lowercase hex digits per byte
   - the range count of every Class_Table and the code point count of every Contraction_Letter_Set
5. IF the Tokenizer_File is absent or fails any check in criterion 2 when `make inspect-tokenizer` runs, THEN THE Tokenizer_Inspector SHALL print one error line naming the file and the failed check, print no header fields or section summaries, and exit with a non-zero status.
6. WHEN the tokenizer reader test runs, THE tokenizer reader test SHALL do the following:
   - check the round-trip property of criterion 3
   - open one corrupted copy of a valid Tokenizer_File for each check in criterion 2, and confirm the Tokenizer_Reader raises an error naming that check
   - print `TOKENIZER-READER TESTS: all passed` as its final line and exit with status 0 if every assertion holds
7. IF the tokenizer reader test finds a round-trip mismatch, or a corrupted copy is accepted or reported under a different check, THEN THE tokenizer reader test SHALL print the id or field with the expected and actual values, or the name of the corruption, and exit with a non-zero status.

### Requirement 14: Deterministic, safe conversion

**User Story:** As the developer, I want both converters to produce identical bytes from identical input and never to leave a half-written file that looks valid, so that the milestone gate holds and an interrupted run cannot poison later milestones.

#### Acceptance Criteria

1. WHEN `make convert` runs and the Config_Checker, the Weight_Converter and the Tokenizer_Converter each exit with status 0, THE Build_System SHALL run them in that order, print one line per output file with the file name and its SHA-256 as 64 lowercase hex digits, print `CONVERT: done` as the final line, and exit with status 0.
2. FOR ALL runs of the Converters on the same Checkpoint with the same converter source, THE Weight_File and the Tokenizer_File SHALL be byte-identical to the files of every other run, as checked by the convert determinism test in criterion 4 (idempotence).
3. THE Converters SHALL write output bytes that depend only on the Checkpoint file contents and the converter source. The Weight_Header, the Tensor_Directory and the Tokenizer_File SHALL contain no timestamp, no host name, no absolute path and no environment variable value.
4. WHEN `tests/integration/convert-determinism.sh` runs, THE convert determinism test SHALL do the following in order: run `make convert`; record the SHA-256 and the inode number of the Weight_File and the Tokenizer_File; run `make convert` a second time with `TZ` and `LC_ALL` set to values different from the first run and with both outputs forced to regenerate; check that both inode numbers changed; check that both hashes are equal; check that the output of `hostname` and the absolute repository path appear nowhere in the Weight_Header, the Tensor_Directory or the Tokenizer_File. If all checks pass, it SHALL print `CONVERT-DETERMINISM TESTS: all passed` and exit with status 0.
5. IF the hashes from the two runs differ, an inode number is unchanged after the second run, or the host name or the repository path occurs in a checked region, THEN THE convert determinism test SHALL print the file name and the failed check (with both hashes when the hashes differ) and exit with a non-zero status.
6. THE Converters SHALL write each output to a temporary file in the destination directory under a name that differs from the final name, flush the temporary file to disk, and only then rename it to the final name.
7. IF the destination file system has fewer free bytes than the exact size of the Weight_File to be written, THEN THE Weight_Converter SHALL print the required and available byte counts, exit with a non-zero status before creating the temporary file, and leave any existing Weight_File unmodified. WHEN the environment variable `COBOTRON_FAKE_FREE_BYTES` is set, the Weight_Converter SHALL use its value as the free byte count instead of querying the file system. Only tests set this variable, so the check can be exercised without sudo or a full disk; `make convert` leaves it unset.
8. IF the Config_Checker, the Weight_Converter or the Tokenizer_Converter exits with a non-zero status during `make convert`, THEN THE Build_System SHALL skip the steps after it, print the name of the failed step, and exit with a non-zero status without printing `CONVERT: done`.
9. IF a Checkpoint file is missing when `make convert` runs, THEN THE Build_System SHALL print the name of the missing file and a line saying that `make download` must run first, exit with a non-zero status, and leave any existing Weight_File and Tokenizer_File unmodified.
10. IF a Converter receives SIGINT or SIGTERM, or fails, before renaming its temporary file, THEN THE Converter SHALL delete its temporary file, exit with a non-zero status, and leave the file at the final name byte-identical to its state before the run, or absent if it was absent. The convert interruption test SHALL send SIGTERM to the Weight_Converter while it writes and check these conditions.
11. WHEN the convert interruption test runs, THE convert interruption test SHALL also run the Weight_Converter with `COBOTRON_FAKE_FREE_BYTES` set to the Weight_File size minus 1, and check that the Weight_Converter exits with a non-zero status, prints the required and available byte counts, creates no temporary file and leaves the existing Weight_File byte-identical. The convert interruption test SHALL print `CONVERT-INTERRUPT TESTS: all passed` and exit with status 0 only if the checks of criterion 10 and of this criterion hold.

### Requirement 15: Format documentation

**User Story:** As the developer, I want both binary layouts documented field by field, so that I can write the COBOL readers in M3 and M4 from the documents alone.

#### Acceptance Criteria

1. THE Format_Docs SHALL describe the Weight_Header, the Tensor_Directory entry, the Tokenizer_File header and each fixed-size entry type of the Tokenizer_File sections in one Markdown table per structure. Each table SHALL sit under a heading that names its structure and SHALL have the columns offset, size, type, endianness, name and meaning, in that order. Offsets and sizes SHALL be decimal byte counts from the start of the structure.
2. THE `docs/weight-format.md` document SHALL list the Canonical_Order together with the name pattern and the numeric shape of every tensor kind: `tok_embeddings`, `attn_norm`, `wq`, `wk`, `wv`, `wo`, `ffn_norm`, `w1`, `w3`, `w2` and `norm`. It SHALL also state:
   - the 64-byte alignment rule;
   - that the output projection reuses `tok_embeddings` when the tied-embeddings flag is set;
   - the Header_Checksum algorithm, with a worked example that gives the input bytes and the expected Header_Checksum value; the definition of the Payload_Checksum as the SHA-256 of the data region from the data offset to the end of the file; and that the Weight_Loader checks only the Header_Checksum at start-up;
   - the RoPE pairing convention, which pairs element j with element j + 32 inside each 64-element head because the rows of wq and wk are stored unpermuted;
   - the fixed order in which the Weight_Reader runs its checks (Requirement 9 criterion 8), one check per line, using the same check names that the Weight_Reader's errors use.
3. THE `docs/tokenizer-format.md` document SHALL describe:
   - the Sorted_Index ordering, which is unsigned byte-wise comparison with a proper prefix sorting before any longer string that starts with it;
   - the Merge_Table sort key, which is left id ascending, then right id ascending;
   - the meaning of the `ignore_merges` flag, which is that a pretoken whose bytes equal one Regular_Token's Token_Bytes is emitted as that id without BPE;
   - the Pretokenizer_Regex construct that each Class_Table and each Contraction_Letter_Set answers;
   - for each variable-length section (Token_Bytes, Special_Token text, Pretokenizer_Regex), its encoding and how a reader finds its length.
4. WHEN the documentation consistency test runs, alone or from `make test`, THE documentation consistency test SHALL compare each Format_Docs field table with the Converter layout in both directions, covering name, offset, size, type and endianness. It SHALL also compare the tensor kind shapes in `docs/weight-format.md` with the shapes the Weight_Converter expects, and recompute the worked Header_Checksum example with the Weight_Reader. It SHALL also compare the check order listed in `docs/weight-format.md` with the order the Weight_Reader actually uses, name for name and position for position. If every comparison matches, the test SHALL print `FORMAT-DOCS TESTS: all passed` as its final line and exit with status 0.
5. IF a Format_Docs field table differs from the Converter layout, lists a field the layout lacks, omits a field the layout has, or cannot be parsed into the six columns, or IF the worked Header_Checksum example does not match, or IF the check order in `docs/weight-format.md` has a missing, extra or out-of-place check name compared with the Weight_Reader, THEN THE documentation consistency test SHALL print one line per mismatch with the document, the structure, the field name and both values (for a check order mismatch, the position and both check names), and exit with a non-zero status after reporting every mismatch.
6. FOR ALL field tables in the Format_Docs, THE fields SHALL cover every byte from offset 0 to the structure size exactly once, with padding and reserved bytes listed as named fields, and the field sizes SHALL sum to the structure size stated in the same document (invariant).
7. THE Format_Docs SHALL contain a type legend that defines every name used in a type column. For each type, the legend SHALL give the size in bytes, the signedness and the GnuCOBOL USAGE from the `tech.md` type mapping that reads it.
8. THE documentation consistency test SHALL run to completion and give the same result whether or not any file exists under `models/`.

### Requirement 16: Acceptance fixture

**User Story:** As the developer, I want the prompt ids and the greedy answer ids for "What is the capital of Poland?" recorded from float32 transformers on CPU, with the template date pinned, so that M4 to M6 compare against a fixed reference.

#### Acceptance Criteria

1. WHEN `make fixtures` runs, THE Fixture_Generator SHALL render the Acceptance_Prompt as a single user message with no system message, using the Checkpoint chat template, `add_generation_prompt=True` and `date_string` set to the Pinned_Date, and record the rendered text and its token ids in the Acceptance_Fixture.
2. IF the ids from the chat template differ from the ids from encoding the rendered text with `add_special_tokens=False`, or the first prompt id is not 128000, or id 128000 occurs more than once in the prompt ids, or the rendered text does not end with `<|start_header_id|>assistant<|end_header_id|>` followed by exactly two newline characters, THEN THE Fixture_Generator SHALL print the name of the failed check and exit with a non-zero status without writing the Acceptance_Fixture.
3. IF the rendered text lacks the line `Today Date: 26 Jul 2024`, or transformers finds no chat template in the Checkpoint, THEN THE Fixture_Generator SHALL print the reason and exit with a non-zero status without writing the Acceptance_Fixture.
4. WHEN the Fixture_Generator generates the answer, THE Fixture_Generator SHALL load the model in float32 on CPU with the `eager` attention implementation and a torch thread count fixed in the Fixture_Generator source. It SHALL choose each answer id as the argmax of the next-token logits, taking the lowest id on ties, with no temperature, top-p, top-k or repetition penalty applied. It SHALL stop at the first id that appears in the `generation_config.json` end-of-sequence list, or after 128 new tokens, with the stop id counted among the 128.
5. THE Acceptance_Fixture SHALL record the prompt ids, the prompt id count, the answer ids, the decoded answer text, the stop id, the Pinned_Date, the maximum new token count (128), the torch thread count, the attention implementation, the versions of torch, transformers and tokenizers, and the SHA-256 of `model.safetensors`, `tokenizer.json` and `tokenizer_config.json`. The answer ids SHALL be the generated ids after the prompt with the stop id excluded, the decoded answer text SHALL be the `tokenizers` decoding of those answer ids, and the prompt id count SHALL equal the length of the prompt ids.
6. IF the generated answer reaches 128 new tokens without an end-of-sequence id, or any loaded model parameter has a dtype other than float32, THEN THE Fixture_Generator SHALL print the decoded text or the offending parameter name and exit with a non-zero status without writing the Acceptance_Fixture.
7. WHEN `make test-fixtures-determinism` runs, THE Build_System SHALL run the fixtures determinism test `tests/integration/fixtures-determinism.sh`. The fixtures determinism test SHALL run `make fixtures` twice in place on the same Checkpoint and Venv and record the SHA-256 of the Acceptance_Fixture after each run. Because the second run generates content identical to the existing file, it falls under "every other case" of criterion 10 and rewrites the same bytes through a temporary file and a rename. The test SHALL print `FIXTURES-DETERMINISM TESTS: all passed` and exit with status 0 if both runs exit with status 0 and the two hashes are equal. Otherwise it SHALL print the failing run's output or both hashes and exit with a non-zero status (idempotence). The Acceptance_Fixture SHALL be UTF-8 JSON with sorted keys and fixed indentation, end with one newline, and contain no timestamps, host names or absolute paths.
8. WHEN the Fixture_Generator finishes, THE Fixture_Generator SHALL print `FIXTURES: acceptance.json (<n> prompt ids, <m> answer ids)` with the measured counts.
9. IF the SHA-256 of one or more of `model.safetensors`, `tokenizer.json` and `tokenizer_config.json` matches no source entry in the Checkpoint_Lock, THEN THE Fixture_Generator SHALL check all three files, print every mismatched file name with its expected and actual hashes, and exit with a non-zero status, all before loading the model.
10. IF an Acceptance_Fixture already exists and the newly generated content differs from it, THEN THE Fixture_Generator SHALL print the names of the differing fields, leave the existing Acceptance_Fixture unmodified and exit with a non-zero status. In every other case it SHALL write the new content to a temporary file in `tests/fixtures/` and rename that file to the final name. To regenerate the Acceptance_Fixture on purpose, the developer deletes the existing file first.

### Requirement 17: Tokenizer fixtures

**User Story:** As the developer, I want about twenty tokenizer cases recorded from Hugging Face covering the hard inputs, so that M4 has fixed id-for-id targets and stage-by-stage debugging data.

#### Acceptance Criteria

1. THE Tokenizer_Fixture SHALL contain between 20 and 40 cases. Each case SHALL have a non-empty input of valid UTF-8 of at most 1024 bytes, and no two cases SHALL have the same input. Each case SHALL be labelled with exactly one of these categories, and each category SHALL have at least 2 cases:
   - ASCII prose
   - Polish text that contains at least one of `ąćęłńóśźżĄĆĘŁŃÓŚŹŻ`
   - emoji, with at least one case in the category containing U+200D
   - whitespace runs, with at least one case in the category containing U+0009 and at least one containing U+000D U+000A
   - numbers, containing a run of at least 4 consecutive ASCII digits
   - source code
   - English contractions, containing an apostrophe followed by `s`, `t`, `re`, `ve`, `m`, `ll` or `d`
   - Special_Token text, containing the literal text of at least one Special_Token
2. THE Tokenizer_Fixture SHALL record the following for each case:
   - the category
   - the input text
   - the input as UTF-8 hex
   - the pretokens as hex of their Token_Bytes, as produced by the pinned `tokenizers` pre-tokenizer on each text segment between Special_Token occurrences, with each Special_Token occurrence recorded as one pretoken
   - the ids from encoding the input with the pinned `tokenizers` package loaded from the Checkpoint `tokenizer.json`, with `add_special_tokens=False`
   - the text decoded from those ids with special tokens kept
3. IF decoding the recorded ids of a case without a Special_Token string does not give the input text byte for byte, THEN THE Fixture_Generator SHALL print the case index and the UTF-8 hex of both texts, exit with a non-zero status, and leave the existing Tokenizer_Fixture unmodified.
4. WHEN the tokenizer fixture test runs, THE tokenizer fixture test SHALL regenerate the Tokenizer_Fixture into a temporary location, compare it byte for byte with the committed Tokenizer_Fixture, and check criteria 1, 2, 6 and 7. If every check passes, it SHALL print `TOKENIZER-FIXTURE TESTS: all passed` and exit with status 0. If a check fails, it SHALL print the failed check and the case index, and exit with a non-zero status.
5. THE Fixture_Generator SHALL take the Tokenizer_Fixture input texts and categories from a committed source file under `tools/` and write the cases in that file's order. Every Tokenizer_Fixture field SHALL be produced by the Fixture_Generator.
6. FOR ALL Tokenizer_Fixture cases, the concatenation of the recorded pretokens SHALL equal the input bytes, and every recorded id SHALL be in the range 0 to 128255 (invariant).
7. FOR ALL Tokenizer_Fixture cases that contain a Special_Token string, the recorded ids SHALL contain that Special_Token's id once per occurrence of its literal text in the input.
8. IF the source file of input texts breaks the case count, length, uniqueness, UTF-8 validity or category coverage rules of criterion 1, THEN THE Fixture_Generator SHALL print each broken rule with the affected case index or category, exit with a non-zero status, and leave the existing Tokenizer_Fixture unmodified.

### Requirement 18: Build targets and M1 test suite

**User Story:** As the developer, I want a make target for every step and one command that runs all M1 tests, so that each task ends with a command and an expected line.

#### Acceptance Criteria

1. WHEN `make help` runs, THE Build_System SHALL exit with status 0 and print one line per target. Each line SHALL start with the target name, followed by a description of at most 80 characters. The lines SHALL cover at least `bootstrap`, `venv`, `venv-check`, `toolchain-check`, `download`, `check-config`, `convert`, `inspect-weights`, `inspect-tokenizer`, `fixtures`, `lint`, `test` and `test-fixtures-determinism`. Every target that `make help` prints SHALL be defined in the Makefile, so that `make -n <target>` exits with status 0 for each one.
2. WHEN `make test` runs, THE Build_System SHALL run the following in this order, earliest stage first:
   - the Toolchain_Test;
   - the Linter;
   - the repo hygiene test (Requirement 19);
   - the config check test (Requirement 6);
   - the Python tests for Requirements 7 to 15 and 17 in requirement order: the weight layout test (7), the weight content test (8), the weight reader test (9), the tokenizer vocabulary test (10), the tokenizer merges test (11), the class agreement test (12), the tokenizer reader test (13), the documentation consistency test (15) and the tokenizer fixture test (17);
   - the acceptance fixture test, which checks that the Acceptance_Fixture exists and records every field listed in Requirement 16 criterion 5;
   - the convert determinism test (Requirement 14 criterion 4);
   - the convert interruption test (Requirement 14 criteria 10 and 11).

   It SHALL print one result line per test with the test name and `passed` or `FAILED`. If every test passes, it SHALL print `M1 TESTS: all passed` as the final line and exit with status 0. The fixtures determinism test (Requirement 16 criterion 7) runs two full generations, so it SHALL run only under `make test-fixtures-determinism` and not under `make test`.
3. IF any test in the M1_Test_Suite exits with a non-zero status, omits its pass line (`<NAME> TESTS: all passed`, or `LINT: ok` for the Linter), or reports a skipped check, THEN THE Build_System SHALL count that test as failed. It SHALL still run the remaining tests and print a final line that starts with `M1 TESTS: FAILED` and names every failed test. It SHALL exit with a non-zero status and SHALL NOT print `M1 TESTS: all passed`.
4. WHEN a Python test driver in the M1_Test_Suite finishes with every check passed, THE driver SHALL print a final line `<NAME> TESTS: all passed` and exit with status 0. `<NAME>` is the driver's file name without the `test_` or `test-` prefix and without the extension, in upper case, with underscores replaced by hyphens. This follows `structure.md`.
5. IF the Checkpoint, the Venv, the Weight_File, the Tokenizer_File or the Acceptance_Fixture is missing when `make test` starts, or `make venv-check` fails at that point, THEN THE Build_System SHALL print each missing or failing item together with the make target that fixes it (`download`, `venv`, `convert` or `fixtures`). It SHALL exit with a non-zero status before running any test and SHALL NOT print `M1 TESTS: all passed`.
6. WHEN `make test` finishes, THE Build_System SHALL have left every file under `tests/fixtures/` unchanged, confirmed by `git status --porcelain tests/fixtures/` printing nothing.

### Requirement 19: Repository hygiene

**User Story:** As the developer, I want large and secret files kept out of git, so that commits stay small and the token stays private.

#### Acceptance Criteria

1. IF `git check-ignore` exits with a non-zero status for any of the paths `models/`, `models/Llama-3.2-1B-Instruct/model.safetensors`, `models/cobotron/weights.bin`, `models/cobotron/tokenizer.bin`, `build/`, `build/test-toolchain`, `.venv/` or `.hf_token`, THEN the repo hygiene test `tests/integration/repo-hygiene.sh` SHALL print each path that is not ignored and exit with a non-zero status.
2. IF `git ls-files --error-unmatch` exits with a non-zero status for the Acceptance_Fixture, the Tokenizer_Fixture, the Checkpoint_Lock, Pinned_Requirements, either Format_Docs file or the Linter configuration file, THEN the repo hygiene test SHALL print the name of each untracked file and exit with a non-zero status.
3. IF the git index contains any path under `models/`, `build/` or `.venv/`, the path `.hf_token`, or any file larger than 1,048,576 bytes, THEN the repo hygiene test SHALL print each offending path, with its size in bytes for an oversized file, and exit with a non-zero status.
4. IF an HF_Token is available and any file in the git index contains the HF_Token value, THEN the repo hygiene test SHALL print the path of each such file without the HF_Token value and exit with a non-zero status.
5. WHEN the repo hygiene test runs and all of the checks in criteria 1 to 4 pass, THE repo hygiene test SHALL print `REPO-HYGIENE TESTS: all passed` as its final line and exit with status 0.
