# Requirements Document

## Introduction

M9 is the final milestone of the COBOTRON roadmap. The runtime is finished: M1 through M8d built the toolchain, the weight and tokenizer conversion, the COBOL forward pass, the generation loop, the native-float compiler, and the full-screen green terminal UI. What is missing is the way a new person on a fresh Ubuntu 24.04 machine goes from a clone to a working `scripts/cobotron-tui.sh` session, and a README that tells them how.

M9 ships four deliverables and nothing else:

1. An **Installer** (`install.sh` at the repository root) that orchestrates the existing make targets in order (`make bootstrap`, `make download`, `make convert`, `make build/cobotron`), stopping on the first failure with a readable message and never continuing past a failed step. The installer is an orchestrator: it reimplements none of the logic those targets already own.
2. The first real **README** (`README.md`, today a single `# COBOTRON` line) describing what COBOTRON is, the requirements, how to install, how the model is downloaded (the default ungated path plus the optional token mechanism and the manual-download fallback), how to convert, build and run, the known limits, and the license.
3. Keeping and documenting the **Lint** the repository already has: `make lint` runs `ruff check` and `ruff format --check` over `tools/` and `tests/python/`, with `ruff` pinned in `requirements.lock`, already wired into the test suite through `scripts/run-tests.sh`. M9 adds no new linter.
4. The **Tests**: a fast install smoke test that stubs every outside step (no real apt, download, convert or compile) and proves the installer runs the steps in order and stops on a failing step, plus the milestone gate, a clean-clone run of `make test`.

The checkpoint is a single-source lock. `checkpoint-lock.json` lists exactly one source, `unsloth/Llama-3.2-1B-Instruct`, role `mirror`, with no primary entry, and the unsloth mirror is ungated. So `make download` (from `tools/download.py`) already pulls the six checkpoint files with no token, skips when they are all present and match the lock, verifies each file's SHA-256 against the lock, and redacts any token from its output. It reads an optional token from the `HF_TOKEN` environment variable or a `.hf_token` file at the repository root, and would try a primary source before the mirror only if the lock had one. The installer's model step is therefore just `make download`: no interactive token prompt (a token has no effect against a mirror-only lock, so the installer asks for nothing that does nothing), and no Hugging Face license acceptance (the mirror is ungated). Adding a gated `meta-llama` primary entry to the lock is out of scope for M9.

Milestone gate (from `roadmap.md`): `make test` green from a fresh clone.

Facts that shape the requirements (from the real repository files):

- `make download` runs `tools/download.py`, which plans from the present files' SHA-256 only: it skips when every checkpoint file is present and matches a locked source, refuses when a present file matches no locked source, and otherwise downloads the missing files, verifying each against the lock. It makes no network request on the skip or refuse paths.
- The six checkpoint files, in the fixed order used by `tools/checkpoint.py` `CHECKPOINT_FILES` and by `scripts/convert.sh`, are `config.json`, `generation_config.json`, `model.safetensors`, `tokenizer.json`, `tokenizer_config.json`, `special_tokens_map.json`. They live under `models/Llama-3.2-1B-Instruct/`.
- `scripts/convert.sh` (run by `make convert`) already owns the missing-checkpoint-file stop: it checks that every checkpoint file is present before it writes anything, and if one is missing it prints `CONVERT: missing <path>` and `CONVERT: run 'make download' first` and exits non-zero. The installer does not repeat this scan; it surfaces the stop through its own stop-on-failure behaviour. When the files are present `scripts/convert.sh` then runs `make check-config`, the weight converter and the tokenizer converter and prints each output's SHA-256.
- `scripts/bootstrap.sh` (run by `make bootstrap`) checks the Ubuntu 24.04 packages `gnucobol3`, `libopenblas-dev`, `python3.12`, `python3.12-venv`, `gcc`, `make`, and offers to install the missing ones with sudo. It is already covered by `tests/integration/bootstrap-cases.sh` using stubs placed first on PATH and environment overrides, never touching the real apt.
- The supported launcher is `scripts/cobotron-tui.sh`, which resolves the absolute `--weights` and `--tokenizer` paths from the repository root, sets `OPENBLAS_NUM_THREADS` from `nproc`, installs a terminal-restoring trap, and runs `build/cobotron`.
- The M8d logo is a tall eight-row block roughly 109 columns wide, which wraps on a terminal narrower than that and does not fit an 80-column screen. COBOL float math is slow; the measured numbers are in `docs/benchmarks.md`.
- `make test` runs `test-m1` through `test-m5` in order, finishing with the line `M5 TESTS: all passed`. `make lint` is wired into the M1 suite through `scripts/run-tests.sh`.

Out of scope for M9: any new runtime behaviour or COBOL change; any model other than Llama 3.2 1B Instruct float32; a gated `meta-llama` primary source in the lock; a new linter; and any new foreign call (the project calls C only from `cobol/blas.cob` and `cobol/platform.cob`, and M9 touches no COBOL).

## Glossary

- **Installer**: the shell script `install.sh` at the repository root that orchestrates the existing make targets to take a fresh clone to a built runtime; it reimplements none of their logic.
- **Install_Step**: one stage the Installer runs, being the Bootstrap_Step, the Download_Step, the Convert_Step, or the Build_Step, in that order.
- **Bootstrap_Step**: the Install_Step that runs `make bootstrap` (which runs `scripts/bootstrap.sh`), checking and optionally installing the required Ubuntu packages.
- **Download_Step**: the Install_Step that runs `make download` (which runs `tools/download.py`), fetching and verifying the Checkpoint_Files.
- **Convert_Step**: the Install_Step that runs `make convert` (which runs `scripts/convert.sh`), regenerating `models/cobotron/weights.bin` and `models/cobotron/tokenizer.bin`.
- **Build_Step**: the Install_Step that runs `make build/cobotron`, producing the runtime binary `build/cobotron`.
- **Checkpoint_Files**: the six downloaded Hugging Face files, in the fixed order `config.json`, `generation_config.json`, `model.safetensors`, `tokenizer.json`, `tokenizer_config.json`, `special_tokens_map.json`, matching `tools/checkpoint.py` `CHECKPOINT_FILES` and `scripts/convert.sh`.
- **Checkpoint_Directory**: the directory `models/Llama-3.2-1B-Instruct/` that holds the Checkpoint_Files.
- **Checkpoint_Lock**: the file `checkpoint-lock.json` at the repository root listing the accepted sources, each with a repository revision and the SHA-256 of every Checkpoint_File; in M9 it has exactly one source, the ungated `unsloth/Llama-3.2-1B-Instruct` mirror, with no primary entry.
- **Token_Mechanism**: the existing optional Hugging Face token input that `tools/download.py` reads, being the `HF_TOKEN` environment variable first, then a `.hf_token` file at the repository root; it is redacted from all Download_Step output and has no effect against a mirror-only Checkpoint_Lock.
- **Manual_Download_Fallback**: the documented procedure for placing the six Checkpoint_Files into the Checkpoint_Directory by hand when `make download` cannot reach the network, followed by re-running `make download` or `make convert` so the SHA-256 check still runs.
- **Launcher**: the shell script `scripts/cobotron-tui.sh`, the supported way to run the green-screen TUI.
- **Readme**: the file `README.md` at the repository root.
- **Lint_Target**: the existing `make lint` target that runs `ruff check` and `ruff format --check` over `tools/` and `tests/python/`, with `ruff` pinned in `requirements.lock`.
- **Install_Smoke_Test**: the fast test driver that exercises the Installer with every Install_Step stubbed, asserting step order, stop-on-failure, and readable messages, without a real apt, download, convert, or compile.
- **Live_Install_Test**: the opt-in `make test-install` target that runs the real `./install.sh` end to end, with no stub and no `MAKE` override, so the four real Install_Steps run, then checks that `build/cobotron` exists and is executable; it may access the network and take real time, and is not part of the `make test` chain.
- **Clean_Clone_Gate**: the milestone gate, a run of `make test` from a fresh clone, which must finish with the line `M5 TESTS: all passed` and exit status 0.
- **Success_Exit_Code**: the process exit code 0, meaning a run completed normally.

## Requirements

### Requirement 1: Orchestrate the install steps in order

**User Story:** As a new user on a fresh machine, I want one script that runs the setup steps in the right order, so that I reach a built runtime without knowing the individual make targets.

#### Acceptance Criteria

1. THE Installer SHALL run the Install_Steps in the order Bootstrap_Step, Download_Step, Convert_Step, Build_Step.
2. THE Installer SHALL run the Bootstrap_Step by invoking `make bootstrap`.
3. THE Installer SHALL run the Download_Step by invoking `make download`.
4. THE Installer SHALL run the Convert_Step by invoking `make convert`.
5. THE Installer SHALL run the Build_Step by invoking `make build/cobotron`.
6. WHEN every Install_Step succeeds, THE Installer SHALL terminate with the Success_Exit_Code.
7. WHEN the Installer begins an Install_Step, THE Installer SHALL write a message naming that Install_Step to standard output before running it.

### Requirement 2: Stop on the first failing step

**User Story:** As a user, I want the installer to stop at the first thing that fails, so that a later step does not run on a broken half-setup and I see which step failed.

#### Acceptance Criteria

1. IF an Install_Step exits with a non-zero status, THEN THE Installer SHALL stop without running any later Install_Step.
2. IF an Install_Step exits with a non-zero status, THEN THE Installer SHALL write a message naming the failed Install_Step to standard error.
3. IF an Install_Step exits with a non-zero status, THEN THE Installer SHALL terminate with a non-zero exit status.

### Requirement 3: Delegate all download logic to the existing tooling

**User Story:** As a maintainer, I want the installer to reuse the existing download path instead of reimplementing it, so that the lock verification, skip, fallback, and redaction logic stays in one place.

#### Acceptance Criteria

1. THE Installer SHALL obtain the Checkpoint_Files only by running the Download_Step (`make download`) and SHALL NOT perform any file fetch of its own.
2. THE Installer SHALL NOT prompt for, read, or pass a Hugging Face token, because the Token_Mechanism already read by `tools/download.py` has no effect against the mirror-only Checkpoint_Lock.
3. THE Installer SHALL NOT write the value of the `HF_TOKEN` environment variable or the contents of a `.hf_token` file to standard output, to standard error, or to any log.
4. THE Installer SHALL NOT compute or verify a SHA-256 of any Checkpoint_File, because the Download_Step already verifies each file against the Checkpoint_Lock.

### Requirement 4: Rely on the convert step for the missing-file stop

**User Story:** As a user, I want a clear stop if the model files are not in place before conversion, without the installer duplicating a check the convert step already performs, so that the missing-file stop stays owned by one piece of tooling.

#### Acceptance Criteria

1. WHEN the Download_Step has succeeded, THE Installer SHALL treat the Checkpoint_Files as present, because a successful Download_Step leaves every Checkpoint_File present and verified against the Checkpoint_Lock.
2. THE Installer SHALL NOT scan the Checkpoint_Directory for the Checkpoint_Files, because the Convert_Step already checks that every Checkpoint_File is present before it writes anything.
3. IF any of the six Checkpoint_Files `config.json`, `generation_config.json`, `model.safetensors`, `tokenizer.json`, `tokenizer_config.json`, `special_tokens_map.json`, checked in that order, is absent from the Checkpoint_Directory when the Convert_Step runs, THEN THE Convert_Step SHALL write `CONVERT: missing <path>` and `CONVERT: run 'make download' first` to standard output and exit with a non-zero status before writing any output.
4. WHEN the Convert_Step exits with a non-zero status because a Checkpoint_File is missing, THE Installer SHALL apply its stop-on-failure behaviour, running no later Install_Step, writing a message naming the failed Convert_Step to standard error, and terminating with a non-zero exit status.

### Requirement 5: README describes the project and its constraints

**User Story:** As a reader, I want the README to say what COBOTRON is and what it needs, so that I know what I am installing and on what machine.

#### Acceptance Criteria

1. THE Readme SHALL state that COBOTRON is a local inference runtime for Llama 3.2 1B Instruct written in GnuCOBOL.
2. THE Readme SHALL state that the only C the runtime uses is OpenBLAS and glibc called straight from COBOL, and that those calls live only in `cobol/blas.cob` and `cobol/platform.cob`.
3. THE Readme SHALL state that the target platform is Ubuntu 24.04.
4. THE Readme SHALL list the required packages `gnucobol3`, `libopenblas-dev`, `python3.12`, `python3.12-venv`, `gcc`, and `make`.
5. THE Readme SHALL state the license under which COBOTRON is distributed.

### Requirement 6: README describes install, convert, build, and run

**User Story:** As a new user, I want the README to give me the commands from clone to a running session, so that I can set COBOTRON up by following it.

#### Acceptance Criteria

1. THE Readme SHALL instruct the user to install by running `./install.sh`.
2. THE Readme SHALL state that converting the model is done with `make convert`.
3. THE Readme SHALL state that building the runtime is done with `make build/cobotron`.
4. THE Readme SHALL instruct the user to run the terminal interface with `scripts/cobotron-tui.sh`.

### Requirement 7: README describes model download and its fallbacks

**User Story:** As a user, I want the README to explain how the model is fetched, so that I understand the default path and what to do without network access.

#### Acceptance Criteria

1. THE Readme SHALL state that the default model download uses `make download` against the ungated `unsloth/Llama-3.2-1B-Instruct` mirror, requiring no Hugging Face license acceptance and no token.
2. THE Readme SHALL describe the optional Token_Mechanism as the `HF_TOKEN` environment variable or a `.hf_token` file at the repository root, used only for a gated primary source if one is ever added to the Checkpoint_Lock, and not needed for the default path.
3. THE Readme SHALL describe the Manual_Download_Fallback for when `make download` cannot reach the network, listing the six Checkpoint_Files `config.json`, `generation_config.json`, `model.safetensors`, `tokenizer.json`, `tokenizer_config.json`, `special_tokens_map.json` and the `models/Llama-3.2-1B-Instruct/` directory they belong in.
4. THE Readme SHALL instruct the user, after a Manual_Download_Fallback, to re-run `make download` or `make convert` so the SHA-256 check against the Checkpoint_Lock still runs.

### Requirement 8: README states the known limits

**User Story:** As a user, I want the README to tell me the rough edges in advance, so that a wrapped logo or a slow answer does not surprise me.

#### Acceptance Criteria

1. THE Readme SHALL state that the eight-row block logo is about 109 columns wide and wraps or does not fit on a terminal narrower than that, including an 80-column screen, so a wide terminal is recommended.
2. THE Readme SHALL state that COBOL float arithmetic is slow and SHALL refer the reader to `docs/benchmarks.md` for the measured numbers.

### Requirement 9: Keep and document the existing lint

**User Story:** As a maintainer, I want the lint the repository already has kept and documented rather than replaced, so that the style checks stay stable and no heavy new linter is introduced.

#### Acceptance Criteria

1. THE Lint_Target SHALL run `ruff check` and `ruff format --check` over `tools/` and `tests/python/`.
2. THE Lint_Target SHALL use the `ruff` version pinned in `requirements.lock`.
3. WHEN `make test` runs the M1 suite, THE M1 suite SHALL run the Lint_Target and SHALL treat a Lint_Target failure as a test failure.
4. THE M9 deliverables SHALL NOT add a linter other than the `ruff`-based Lint_Target.
5. WHEN the Lint_Target passes, THE Lint_Target SHALL print the final line `LINT: ok` and exit with the Success_Exit_Code.

### Requirement 10: Install smoke test with stubbed steps

**User Story:** As a maintainer, I want a fast test that proves the installer's orchestration without running the real steps, so that I can trust the ordering and stop-on-failure behaviour without a full setup.

#### Acceptance Criteria

1. THE Install_Smoke_Test SHALL run the Installer with each Install_Step replaced by a stub placed first on PATH or selected by an environment override, so that no real apt, download, convert, or compile runs.
2. THE Install_Smoke_Test SHALL assert that the Installer runs the Install_Steps in the order Bootstrap_Step, Download_Step, Convert_Step, Build_Step.
3. THE Install_Smoke_Test SHALL assert that when a stubbed Install_Step exits with a non-zero status, the Installer runs no later Install_Step and terminates with a non-zero exit status.
4. THE Install_Smoke_Test SHALL assert that the Installer writes a message naming each Install_Step it begins and a message naming a failed Install_Step.
5. THE Install_Smoke_Test SHALL NOT load the model, download any file, or run the real converters or compiler.
6. THE Install_Smoke_Test SHALL complete in under one minute.
7. WHEN the Install_Smoke_Test passes, THE Install_Smoke_Test SHALL print the final line `INSTALL-SMOKE TESTS: all passed` and exit with the Success_Exit_Code.

### Requirement 11: Clean-clone gate

**User Story:** As the project owner, I want `make test` to pass from a fresh clone, so that the milestone is proven on the same starting point a new user has.

#### Acceptance Criteria

1. WHEN `make test` is run from a fresh clone with the model converted, THE Clean_Clone_Gate SHALL run `test-m1` through `test-m5` in order.
2. WHEN every suite in the Clean_Clone_Gate passes, THE Clean_Clone_Gate SHALL print the final line `M5 TESTS: all passed` and exit with the Success_Exit_Code.
3. THE Clean_Clone_Gate SHALL run the Install_Smoke_Test as part of the M9 tests reached through `make test`.

### Requirement 12: Opt-in live end-to-end install test

**User Story:** As the project owner, I want an opt-in end-to-end test that proves `install.sh` really drives the existing targets to a working binary on a real machine, so that I gain install confidence without slowing the default `make test` or putting the network in its path.

#### Acceptance Criteria

1. THE Live_Install_Test SHALL be a `.PHONY` make target named `test-install`.
2. WHEN the Live_Install_Test runs, THE Live_Install_Test SHALL invoke the real `./install.sh` with no Install_Step stub and no `MAKE` override, so that the Bootstrap_Step, Download_Step, Convert_Step, and Build_Step all run against the real tooling.
3. WHEN `./install.sh` exits with the Success_Exit_Code, THE Live_Install_Test SHALL verify that `build/cobotron` exists and is an executable file.
4. IF `./install.sh` exits with a non-zero status, THEN THE Live_Install_Test SHALL terminate with a non-zero exit status.
5. IF `build/cobotron` is absent or is not an executable file after `./install.sh` exits with the Success_Exit_Code, THEN THE Live_Install_Test SHALL terminate with a non-zero exit status.
6. WHEN `./install.sh` exits with the Success_Exit_Code and `build/cobotron` exists and is executable, THE Live_Install_Test SHALL print the final line `INSTALL-LIVE TESTS: all passed` and exit with the Success_Exit_Code.
7. THE `make test` chain SHALL run only `test-m1` through `test-m5`, SHALL finish with the line `M5 TESTS: all passed`, and SHALL NOT invoke the Live_Install_Test.
8. WHILE `make test` runs, THE `make test` chain SHALL make no network request, and THE Live_Install_Test SHALL be the only test permitted to access the network.
9. WHERE the required Ubuntu packages are already installed, THE Live_Install_Test SHALL run the Bootstrap_Step without a sudo prompt, because `scripts/bootstrap.sh` prompts for sudo only when a package is missing and standard input is a terminal, and otherwise reports the packages present and exits with the Success_Exit_Code.
10. WHERE the Checkpoint_Files are already present and verified against the Checkpoint_Lock, THE Live_Install_Test SHALL complete the Download_Step without a network fetch, because `make download` skips and prints `DOWNLOAD: checkpoint present, skipped`, and otherwise performs the full mirror fetch of the Checkpoint_Files.
