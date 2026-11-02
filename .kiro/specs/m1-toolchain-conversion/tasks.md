# Implementation Plan: M1 toolchain, download, conversion and fixtures

## Overview

The plan follows the pipeline order of the design, earliest stage first: system packages, Python environment, lint, the COBOL toolchain smoke test, checkpoint lock and download, constants and config check, atomic output, the weight file, the tokenizer file, conversion orchestration, format documentation test, fixtures, repo hygiene, the test runner, and the milestone gate. Languages are those of the design: Python 3.12 for `tools/` and `tests/python/`, POSIX shell plus bash for `scripts/` and `tests/integration/`, GNU make, and GnuCOBOL free format for the one COBOL test driver. No C source is written anywhere.

Conventions for every task:

- Every leaf task ends with a gate: "Gate: `<command>` → last line `<line>`", with exit status 0. The task is done only after the gate has been run and its last lines and exit code shown to the user. A clean compile or import is never a gate.
- Commands run from the repository root. Python gates use `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python …`, which is what the Makefile exports.
- Where a module has no command of its own, the gate is a one-line Python call whose printed value comes from the design (for example a worked checksum), or the test driver of the next sub-task, stated as "Gate (shared with N.M)".
- After task 3, `make lint` must keep printing `LINT: ok`; every task that adds Python files keeps it green.
- `models/` cannot be read with file tools (`.kiroignore`); shell commands (`sha256sum`, `python`) may read it.
- Disk is tight (about 19 GB free). Before any step that writes `models/cobotron/weights.bin`, check `df -B1 models` shows at least 10 GB free; reader corruption tests use sparse synthetic files only.
- Fixtures under `tests/fixtures/` are produced only by `tools/make_fixtures.py`. Never edit a fixture or loosen a check to make a test pass.
- Any task that writes COBOL lists, in its result, each non-obvious COBOL feature used, one sentence each.

## Tasks

- [x] 1. Makefile skeleton and system packages
  - [x] 1.1 Create the Makefile skeleton and ignore rules
    - `Makefile` with `PY`, `COBC`, `COBFLAGS := -x -free -fstatic-call`, `CONFIG ?=`, `LINT_DIRS := tools tests/python`, exported `PYTHONPATH=$(CURDIR)` and `PYTHONPYCACHEPREFIX=$(CURDIR)/build/pycache`
    - `help` target: `awk` over `## description` comments, one line per target, descriptions at most 80 characters
    - Add `.ruff_cache/` and `.hypothesis/` to `.gitignore`; confirm `models/`, `build/`, `.venv/`, `.hf_token` are already ignored
    - _Requirements: 18.1, 19.1_
    - Gate: `make help` → last line starts with `help` (the only target so far), exit 0

  - [x] 1.2 Write `scripts/bootstrap.sh` and the `bootstrap` target
    - OS check via `${COBOTRON_OS_RELEASE:-/etc/os-release}` with exactly one `BOOTSTRAP: warning:` line on mismatch or absence
    - `dpkg-query` status check of the six Required_Packages in order; version lines for cobc, libopenblas-dev and python3.12; missing list and exact `sudo apt-get install -y …` command; `[ -t 0 ]` prompt `[y/N]`; re-check after install; `BOOTSTRAP: still missing:` on failure
    - `sudo`, `apt-get`, `dpkg-query` looked up on `PATH`; `make bootstrap` passes stdin through and propagates the status
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 1.8, 1.9_
    - Gate: `make bootstrap` → last line `BOOTSTRAP: all packages present`

  - [x] 1.3 Write `tests/integration/bootstrap-cases.sh`
    - Stub `dpkg-query`, `sudo`, `apt-get` in a temp dir on `PATH`; `COBOTRON_OS_RELEASE` for absent, non-Ubuntu and 24.04 cases; tty cases through `script -qec` answering `y`, `n`, empty line and EOF; non-tty case; install failure and still-missing case
    - Assert exit status, sudo invocation log (never invoked except after `y`), the warning line count and the printed command
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 1.8_
    - Gate: `tests/integration/bootstrap-cases.sh` → last line `BOOTSTRAP-CASES TESTS: all passed`

- [x] 2. Python environment with exact pins
  - [x] 2.1 Write `requirements.in` and `scripts/freeze-requirements.sh`, and produce `requirements.lock`
    - Pins from the design: `torch==2.6.0`, `transformers==4.48.3`, `tokenizers==0.21.0`, `safetensors==0.5.2`, `numpy==2.2.3`, `huggingface_hub==0.28.1`, `ruff==0.9.6`, `hypothesis==6.125.3`; if one does not exist, take the nearest existing release and report the change
    - Freeze in `build/freeze-venv`: torch from the CPU index first, then `requirements.in`, then `pip freeze --all` without `pip==`, `+cpu` stripped, sorted, one `name==version` per line
    - The script prints `FREEZE: wrote requirements.lock (<n> packages)` as its final line (network required)
    - _Requirements: 3.2_
    - Gate: `scripts/freeze-requirements.sh` → last line `FREEZE: wrote requirements.lock (<n> packages)`

  - [x] 2.2 Write `tools/__init__.py`, `tools/venv_check.py`, `scripts/venv.sh`, and the `venv` and `venv-check` targets
    - `venv_check.compare(lock, installed)` pure, PEP 503 name normalisation, `+cpu` stripped on torch, `pip` ignored; `main()` prints Python and the six package versions, checks 3.12, no CUDA, prints `MISMATCH <name> pinned=… installed=…` lines, then `VENV CHECK: ok` or `VENV CHECK: FAILED`; `make venv-check` prints `VENV CHECK: FAILED` itself if `.venv/` is missing
    - `venv.sh`: create path (steps 1 to 5, `--no-deps`, `pip check`, remove `.venv/` on failure with `VENV: error: step <n> (<description>) failed`), up-to-date path (`VENV: up to date`), repair path (reinstall, uninstall extras, `VENV: error: uninstall <pkg> failed`, recheck)
    - _Requirements: 3.1, 3.3, 3.4, 3.5, 3.6, 3.7, 3.8_
    - Gate: `make venv && make venv-check` → last line `VENV CHECK: ok`

  - [x] 2.3 Write `tests/python/harness.py` and the venv comparison property test
    - `harness.py`: `Run.check`, `Run.finish`, `driver_name`, and the shared hypothesis `PBT` settings (`max_examples=200, derandomize=True, database=None, deadline=None`); hypothesis failures become `Run.check` failures with the falsifying example
    - `tests/python/test_venv_check.py` with the property tag comment
    - **Property 18: venv comparison reports exactly the differences**
    - **Validates: Requirements 3.2, 3.4, 3.5**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_venv_check.py` → last line `VENV-CHECK TESTS: all passed`

- [x] 3. Python lint
  - [x] 3.1 Write `ruff.toml` and the `lint` target
    - `target-version = "py312"`, `line-length = 100`, `select = ["E", "F", "W", "I", "B", "UP"]`
    - `make lint`: ruff pin from `requirements.lock`; `LINT: expected ruff <v>` with `LINT: venv missing` or `LINT: installed ruff <w>` and no mode run; then `ruff check --no-fix` and `ruff format --check` over `$(LINT_DIRS)`, both always run; `LINT: check failed` / `LINT: format-check failed`; `LINT: ok` only if both pass
    - _Requirements: 4.1, 4.2, 4.3, 4.4, 4.5, 4.6_
    - Gate: `make lint` → last line `LINT: ok`

  - [x] 3.2 Write `tests/integration/lint-cases.sh`
    - Temp dirs with a check-only offender and a format-only offender passed through `LINT_DIRS`; assert both modes run, each failing mode is named, `LINT: ok` absent, non-zero status, SHA-256 of every file unchanged; a fake `.venv/bin/ruff` version mismatch case; `ruff check --show-settings tools/__init__.py` reports `Py312`
    - _Requirements: 4.2, 4.4, 4.5, 4.6_
    - Gate: `tests/integration/lint-cases.sh` → last line `LINT-CASES TESTS: all passed`

- [x] 4. COBOL toolchain smoke test
  - [x] 4.1 Write `tests/cobol/test-toolchain.cob` and the `toolchain-check` target
    - `sgemv_` with every argument BY REFERENCE, `RETURNING OMITTED`, row-major 3x4 A as column-major 4x3 (`'T'`, 4, 3, lda 4), alpha 0.5, beta −2, x and y0 from the design, expected `[2.25, 15.25, 13.75]` as literals moved at run time
    - On mismatch: `MISMATCH y(<i>) expected <e> actual <a>` per element, `MOVE 1 TO RETURN-CODE`; on success `TOOLCHAIN TESTS: all passed` and `MOVE 0 TO RETURN-CODE`
    - Makefile file rule `build/test-toolchain: tests/cobol/test-toolchain.cob` with `$(COBC) $(COBFLAGS) -o $@ $< -lopenblas`; `toolchain-check` runs it with `OPENBLAS_NUM_THREADS=1` then `=4`, also through a pipe
    - Task result lists, one sentence each: `COMP-1`, `BINARY-LONG` vs `PIC 9 COMP`, `OCCURS` arrays and passing the group, `BY REFERENCE`, `RETURNING OMITTED` and `RETURN-CODE`, `-fstatic-call`, the edited picture `PIC -(6)9.9(6)`
    - _Requirements: 2.1, 2.2, 2.3, 2.4, 2.6_
    - Gate: `make toolchain-check | cat` → last line `TOOLCHAIN TESTS: all passed`

  - [x] 4.2 Write `tests/integration/toolchain-mismatch.sh`
    - Copy the test into `build/` with one expected literal changed: build, run, assert one `MISMATCH y(…)` line, non-zero status, no pass line; copy with a syntax error: assert cobc diagnostics are shown, non-zero status, and the binary is not run
    - Task result explains any further COBOL feature used, one sentence each
    - _Requirements: 2.4, 2.5_
    - Gate: `tests/integration/toolchain-mismatch.sh` → last line `TOOLCHAIN-MISMATCH TESTS: all passed`

- [x] 5. Checkpoint: setup gates
  - Run the gates of 1.2, 1.3, 2.2, 2.3, 3.1, 3.2, 4.1 and 4.2 again and show their last lines and exit codes.
  - Ensure all tests pass, ask the user if questions arise.

- [x] 6. Checkpoint lock and downloader
  - [x] 6.1 Write `tools/checkpoint.py` and the pure parts of `tools/download.py`
    - `checkpoint.py`: `CHECKPOINT_DIR`, `CHECKPOINT_FILES` in fixed order, `sha256_file` (8 MiB blocks), `load_lock` (exactly one mirror, at most one primary, primary first, six names per entry), `match_sources`, `primary_in_lock`
    - `download.py`: `read_token(env, repo_root)`, `redact(text, token)`, `plan(present, lock)` returning `Skip`, `Refuse(lines)`, `Download(missing, sources_in_order, notes)` or a lock error, with no I/O
    - _Requirements: 5.1, 5.2, 5.6, 5.9, 5.11, 5.12_
    - Gate (shared with 6.2)

  - [x] 6.2 Write the download plan property test in `tests/python/test_download_plan.py`
    - Exhaustive enumeration: 15,625 states for the two-source lock, 729 for the mirror-only lock; `load_lock` accepts both shapes and rejects missing mirror, duplicate role, primary after mirror
    - **Property 19: The download plan follows the lock**
    - **Validates: Requirements 5.1, 5.2, 5.6, 5.9, 5.11, 5.12**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_download_plan.py` → last line `DOWNLOAD-PLAN TESTS: all passed`

  - [x] 6.3 Write `tools/lock_checkpoint.py` and produce `checkpoint-lock.json`
    - Always lock `unsloth/Llama-3.2-1B-Instruct`; lock `meta-llama/Llama-3.2-1B-Instruct` only when `read_token` finds a token and `HfApi.model_info` succeeds, else print `LOCK: primary not locked: <no HF token | access denied | token rejected>` and continue without asking
    - Per source: newest commit whose six hashes (LFS `sha256` from metadata, small files downloaded to a temp dir and hashed) equal the local checkpoint; fall back to the newest commit and report a non-match
    - Print `LOCK: local checkpoint matches <repo ids>`; if no source matches, print `LOCK: local checkpoint matches no locked source`, exit 1, stop and report to the user
    - Token passed only to `huggingface_hub`, never printed; `checkpoint-lock.json` at the repository root (network required)
    - _Requirements: 5.12_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.lock_checkpoint` → last line `LOCK: local checkpoint matches <repo ids>` (report which ids, and whether the primary was locked)

  - [x] 6.4 Implement the Downloader run in `tools/download.py` and the `download` target
    - Leftover `models/.download-*/` removal; hash present files before `plan`, so skip and refuse make no request; `HF_HOME`, `HF_HUB_CACHE`, telemetry and hf_transfer variables set before importing `huggingface_hub`
    - `fetch_source`: `hf_hub_url` at the locked revision, `build_hf_headers`, `get_session().get(stream=True, timeout=(10, 60))`, `hf_raise_for_status`, 8 MiB chunks with running SHA-256; error classes: gated, 401, not found, `ReadTimeout` (`no data for 60 s`), connection, other HTTP status
    - Primary failure line and mirror fallback; `not in checkpoint lock` note; hash mismatch stops without fallback; `os.replace` into the checkpoint dir; temp dir removed in `finally`; `install_signal_cleanup` is not yet available, so SIGINT/SIGTERM are handled here through `tools.atomic` once task 8 lands (add a minimal handler now, switch to `tools.atomic` in 8.1)
    - All output through `redact()`; top-level handler prints `DOWNLOAD: error: <type>: <message>` without traceback
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10, 5.11_
    - Gate: `make download` → last line `DOWNLOAD: checkpoint present, skipped`

  - [x] 6.5 Add the token precedence and redaction property test to `tests/python/test_download_plan.py`
    - `read_token` over absent, empty, whitespace-only and real values for both sources; `redact` over messages containing the token any number of times; fake session whose errors echo request headers, then search stdout, stderr and the temp dir for the token
    - **Property 20: Token precedence and redaction**
    - **Validates: Requirements 5.2, 5.8**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_download_plan.py` → last line `DOWNLOAD-PLAN TESTS: all passed`

  - [x] 6.6 Add fake-session `main()` cases to `tests/python/test_download_plan.py`
    - Two-source lock: primary gated, 401, timeout, connection error each fall back to the mirror; both fail gives two `DOWNLOAD: error:` lines and exit 1; hash mismatch stops without trying the other source and keeps the file out
    - Pinned single source (criterion 9): no fallback, one error line
    - Mirror-only lock: no primary URL requested, `DOWNLOAD: primary source unavailable: not in checkpoint lock` printed, failing mirror gives exactly one `DOWNLOAD: error:` line and exit 1
    - All runs use a temp copy of the checkpoint dir; the real `models/` is never written
    - _Requirements: 5.3, 5.4, 5.5, 5.7, 5.9, 5.10, 5.11_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_download_plan.py` → last line `DOWNLOAD-PLAN TESTS: all passed`

- [x] 7. Architecture constants and config check
  - [x] 7.1 Write `tools/constants.py`
    - Every Architecture_Constant, the special ids and texts, and `CHECKS` (constant name, `config.json` path, expected value) including the four RoPE scaling parameters and `rope_scaling.rope_type`
    - _Requirements: 6.7_
    - Gate: `grep -rlE '128256|500000|128006' tools/` → last line `tools/constants.py` (and no other line)

  - [x] 7.2 Write `tools/check_config.py` and the `check-config` target
    - `matches` (bool only to bool, numbers by exact equality excluding bool, strings exactly); `run_checks` over `CHECKS`, `bos_token_id`, config.json `eos_token_id` contains 128009, generation_config.json `eos_token_id` is exactly [128001, 128008, 128009], and the five `added_tokens` texts; lines `<CONSTANT> <field> expected=<json> actual=<json|absent> ok|MISMATCH`
    - Every check runs even after failures; missing or invalid files become failure lines with path and reason; `CONFIG CHECK: FAILED` followed by one line per failure; no traceback; `--config` from `CONFIG=`, `--tokenizer` and `--generation-config`
    - _Requirements: 6.1, 6.2, 6.3, 6.4, 6.5, 6.6_
    - Gate: `make check-config` → last line `CONFIG CHECK: all constants match`

  - [x] 7.3 Write the field matching property test in `tests/python/test_config_check.py`
    - **Property 16: Config field matching rules**
    - **Validates: Requirements 6.2**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_config_check.py` → last line `CONFIG-CHECK TESTS: all passed`

  - [x] 7.4 Add the broken-field property test to `tests/python/test_config_check.py`
    - Mutated copies in a temp dir run as subprocesses: every single field changed (same type, other type) and removed, random sets of two or three (seed `20241102`), invalid JSON, missing file; unmodified Checkpoint passes; no traceback in any output
    - **Property 17: Every broken config field is reported**
    - **Validates: Requirements 6.1, 6.3, 6.4, 6.5, 6.6, 6.9**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_config_check.py` → last line `CONFIG-CHECK TESTS: all passed`

- [x] 8. Atomic output
  - [x] 8.1 Write `tools/atomic.py` and switch the Downloader to it
    - `Interrupted(BaseException)`, `install_signal_cleanup()`, `free_bytes()` honouring `COBOTRON_FAKE_FREE_BYTES` (decimal only, else usage error exit 2), `atomic_output()` (stale temp removal, `O_CREAT|O_EXCL`, flush, fsync, `os.replace`, directory fsync, unlink on any exception)
    - Replace the minimal signal handler in `tools/download.py` with `install_signal_cleanup`; entry points exit `128 + signum`
    - _Requirements: 14.6, 14.7, 14.10, 5.5_
    - Gate (shared with 8.2); also `make download` → last line `DOWNLOAD: checkpoint present, skipped`

  - [x] 8.2 Write the atomic output property test `tests/python/check_atomic.py`
    - Small files only: existing content (including absent), output lengths, failure after k bytes before or after fsync; final file unchanged and no temp file on failure, exact bytes on success; prints `CHECK-ATOMIC: ok`
    - **Property 7: Atomic output never leaves a partial file** (small-file part; the real converter part is 12.3)
    - **Validates: Requirements 14.6, 14.10, 11.10**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/check_atomic.py` → last line `CHECK-ATOMIC: ok`

- [x] 9. Weight file: format, documentation, converter, reader, inspector and tests
  - [x] 9.1 Write `tools/binfmt.py` and the layout, codec and checksum parts of `tools/weight_format.py`
    - `binfmt.py`: `Field`, `TYPES`, `pack_fields`, `unpack_fields`
    - `weight_format.py`: `HEADER_FIELDS` (with `payload_sha256` at 208 and 272 reserved bytes), `DIR_ENTRY_FIELDS`, constants and codes, `canonical_tensors()` from `constants.py`, `pack_header`/`unpack_header`, `pack_dir_entry`/`unpack_dir_entry`, `layout()`, `checksum`, `checksum_closed_form`, `CHECKSUM_FIELDS`, `header_checksum`, `PAYLOAD_CHUNK`, `hash_payload`
    - _Requirements: 7.1, 7.2, 7.3, 7.4, 7.5, 7.6, 7.7, 7.9, 7.12_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -c "from tools.weight_format import checksum; print(checksum(b'abc'))"` → last line `2529735737639`

  - [x] 9.2 Write `docs/weight-format.md`
    - Type legend (size, signedness, endianness, GnuCOBOL USAGE); six-column tables for Weight_Header and Tensor_Directory entry covering every byte; Canonical_Order with name patterns and shapes of all eleven tensor kinds; 64-byte alignment; tied embeddings; "Checksums" section with the Header_Checksum algorithm, the three worked examples, the Payload_Checksum definition, the `tail -c +19201 … | sha256sum` command, and that the Weight_Loader checks only the Header_Checksum; RoPE pairing j with j + 32; the 15 `CHECK_ORDER` names one per line with `payload_checksum` last
    - _Requirements: 15.1, 15.2, 15.6, 15.7, 7.13_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -c "from tools.weight_format import header_checksum as h; b=bytes(i%256 for i in range(19200)); print(h(b[:512], b[512:]))"` → last line `7629159092311112821` (the third worked example in the document)

  - [x] 9.3 Write `tools/convert_weights.py`
    - Options `--source` (default the Checkpoint `model.safetensors`) and `--out-dir` (default `models/cobotron`), so tests can use mutated header-only sources and temp dirs
    - Stdlib safetensors header parse and full validation against `canonical_tensors()` before anything is created; `source_sha`; `layout()`; Header_Checksum before writing; free-space check `need <n> bytes, available <m> bytes`
    - Inside `atomic_output`: header with zero `payload_sha256`, directory, padding; tensors in canonical order converted with `(u16.astype('<u4') << 16)` in 16 Mi-element chunks; a streaming payload hasher (exposed as a small class for P27) fed every data and padding byte; `seek(208)` and write the digest; whole-file SHA-256 read back for the summary
    - No torch or transformers import; prints `WEIGHTS: tensors=146 elements=1235814400 bytes=<size> payload_sha256=<hex> sha256=<hex>` from variables
    - Check `df -B1 models` shows at least 10 GB free before the run
    - _Requirements: 8.1, 8.2, 8.3, 8.4, 8.5, 8.6, 7.1, 7.7, 7.12, 14.3, 14.6, 14.7, 14.10_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.convert_weights` → last line starts with `WEIGHTS: tensors=146 elements=1235814400 bytes=4943276800 payload_sha256=`

  - [x] 9.4 Add the Weight_Reader to `tools/weight_format.py`
    - `CHECK_ORDER` (15 names), `WeightFormatError(check, detail)`, `open_weights(path, verify_payload=True)`: read-only mmap, checks 1 to 15 in order, views built only after all pass, mmap closed on failure, `.header`, `.entries`, `.tensor(name)`, `.close()`
    - _Requirements: 9.1, 9.2, 9.3, 9.8, 9.9, 9.10_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -c "from tools.weight_format import open_weights; w=open_weights('models/cobotron/weights.bin'); print(w.tensor('norm').shape, w.tensor('norm').flags.writeable)"` → last line `(2048,) False`

  - [x] 9.5 Write `tools/inspect_weights.py` and the `inspect-weights` target
    - `open_weights(path, verify_payload=False)`; header fields in field order (decimal ints, `repr` floats, lowercase hex digests, `zero`/`NONZERO` for reserved); 146 tensor lines; `INSPECT: error: <path>: <check or reason>` and exit 1 on failure
    - _Requirements: 9.6, 9.7_
    - Gate: `make inspect-weights` → last line `145 norm [2048] offset=4943268608 bytes=8192`

  - [x] 9.6 Write the layout invariant property test in `tests/python/test_weight_layout.py`
    - Own `struct` parsing against the Field tables, independent of `open_weights`; every criterion of Requirement 7 checked with criterion number, field or tensor name, expected and actual on failure; full independent `hashlib` recomputation of the Payload_Checksum over a read-only mmap
    - **Property 2: Weight_File layout invariants**
    - **Validates: Requirements 7.1, 7.3, 7.5, 7.6, 7.7, 7.8, 7.9, 7.10, 7.11, 7.12, 8.1, 8.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_layout.py` → last line `WEIGHT-LAYOUT TESTS: all passed`

  - [x] 9.7 Add the Header_Checksum property test to `tests/python/test_weight_layout.py`
    - Hypothesis over byte strings of length 0 to 20,000 (loop vs closed form, halves below P); arbitrary contents of bytes 64 to 71 and 208 to 239; exhaustive single-byte changes over the real 19,200-byte covered range outside both checksum fields
    - **Property 3: The Header_Checksum matches its model, ignores the checksum fields and detects every single-byte change**
    - **Validates: Requirements 7.5, 15.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_layout.py` → last line `WEIGHT-LAYOUT TESTS: all passed`

  - [x] 9.8 Write the bit-exact conversion property test in `tests/python/test_weight_content.py`
    - Opens with `open_weights` and the default `verify_payload=True` (the Payload_Checksum check of every `make test`); names, order, shapes, tied flag; 8,192-row blocks of `safe_open(...).get_slice(name)[r0:r1].float().view(torch.int32)` against the view as `uint32`; first differing index with both hex patterns
    - **Property 1: bfloat16 to float32 conversion is bit-exact**
    - **Validates: Requirements 8.2, 8.3, 8.7, 8.8, 9.11**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_content.py` → last line `WEIGHT-CONTENT TESTS: all passed`

  - [x] 9.9 Add the invalid safetensors header property test to `tests/python/test_weight_content.py`
    - Header-only mutated sources (8-byte length plus JSON, no data) in a temp dir, run as `tools.convert_weights --source … --out-dir <tmp>` subprocesses: extra name (including `lm_head.weight`), dropped name, changed dim, changed dtype, combinations up to three; every mutated tensor named, non-zero exit, temp dir listing unchanged, SHA-256 of a pre-placed small dummy `weights.bin` unchanged
    - **Property 6: Invalid safetensors headers are rejected with nothing written**
    - **Validates: Requirements 8.5**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_content.py` → last line `WEIGHT-CONTENT TESTS: all passed`

  - [x] 9.10 Write `tests/python/synthetic_weights.py` and the earliest-check property test in `tests/python/test_weight_reader.py`
    - Sparse full-size synthetic files built with the converter's own layout code, cached zero-payload digest in `build/test-cache/zero-payload-<length>.sha256`, one file per case in `build/test-tmp/`, `st_blocks * 512` below 1 MiB guard (`sparse files not supported`), file deleted after each case
    - Full corruption catalogue of the design (17 single cases including header_checksum (a)/(b) and payload_checksum (a)/(b)), all 105 ordered pairs, `verify_payload=False` runs, baseline opens with both settings; real `weights.bin` `st_ino`, `st_size`, `st_mtime_ns` unchanged
    - **Property 5: The Weight_Reader names the earliest failing check**
    - **Validates: Requirements 9.3, 9.5, 9.8, 9.9, 9.10**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_reader.py` → last line `WEIGHT-READER TESTS: all passed`

  - [x] 9.11 Add the codec round-trip property test to `tests/python/test_weight_reader.py`
    - Hypothesis over header values (u64, i32, any f64 bit pattern including NaN payloads and −0.0, any 32-byte digests) and directory entries; real-file round trip of the converter's values with `verify_payload=False`
    - **Property 4: Weight header and directory codec round trip**
    - **Validates: Requirements 9.4, 9.1, 7.2, 7.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_reader.py` → last line `WEIGHT-READER TESTS: all passed`

  - [x] 9.12 Add the Payload_Checksum property test to `tests/python/test_weight_reader.py`
    - Hypothesis over buffers up to 4 MiB, ranges and chunk sizes 1 byte to 1 MiB: `hash_payload` and the converter's streaming hasher (split at arbitrary boundaries) equal `hashlib.sha256(buf[start:end])`; single-byte changes inside the range change the digest, outside do not; the real-file legs are covered by 9.6 and 9.8
    - **Property 27: Payload_Checksum round trip and single-byte detection**
    - **Validates: Requirements 7.12, 9.3, 9.4, 9.11**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_weight_reader.py` → last line `WEIGHT-READER TESTS: all passed`

- [x] 10. Tokenizer file: format, class probes, converter, documentation, reader, inspector and tests
  - [x] 10.1 Write `tools/byte_level.py` and `tools/tokenizer_format.py`
    - GPT-2 byte-to-unicode table with `encode`/`decode`
    - `MAGIC`, `FORMAT_VERSION`, `HEADER_SIZE`, `SECTIONS` (18), all Field tuples, `EXPECTED_PATTERN`, `READER_CHECKS`, `TokenizerFormatError(check, section)`, `build(tokenizer_json, class_sets)` (sections in order at 64-byte boundaries, zero gaps, Sorted_Index by unsigned bytes, Merge_Table sorted by (left, right) with ranks and results, special table, regex, token bytes, class heads and ranges), `open_tokenizer(path)` with the seven checks
    - _Requirements: 10.1, 10.2, 10.3, 10.5, 10.6, 11.1, 11.2, 11.3, 11.4, 11.5, 11.6, 12.1, 12.2, 13.1, 13.2_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -c "from tools import byte_level as b, tokenizer_format as t; print(all(b.decode(b.encode(bytes([i])))==bytes([i]) for i in range(256)), len(t.SECTIONS))"` → last line `True 18`

  - [x] 10.2 Write `tools/classprobe.py`
    - `PROBES` (the design's probe table), `SCALARS` (1,112,064 values), `measure()` with a `ProcessPoolExecutor(max_workers=min(os.cpu_count(), 16))` over 65,536-code-point chunks, results in chunk order; single-alternative `Split(Regex(alt), behavior="removed")` probes for contraction letters; both positions of `e` and `l` measured; `cross_check()` for the full pre-tokenizer rows; `to_ranges()`
    - _Requirements: 12.1, 12.2, 12.4_
    - Gate (shared with 10.3, whose converter calls `measure`)

  - [x] 10.3 Write `tools/convert_tokenizer.py`
    - Option `--source` and `--out` for tests; full validation before writing (configuration, vocabulary, added tokens, merges in both notations), every problem printed with id, byte value, setting or merge position; `e`/`l` position disagreement fails; `build` then `atomic_output(tokenizer.bin)`
    - Prints `TOKENIZER: regular=128000 special=256 sorted=128000 max_token_bytes=<n> merges=<m> regex_bytes=<r> bytes=<size> sha256=<hex>` from the data
    - _Requirements: 10.7, 10.8, 11.7, 11.8, 11.9, 11.10, 11.11, 12.4, 14.3, 14.6, 14.10_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.convert_tokenizer` → last line starts with `TOKENIZER: regular=128000 special=256 sorted=128000 max_token_bytes=`

  - [x] 10.4 Write `docs/tokenizer-format.md`
    - Type legend; six-column tables for the header (all 36 section fields as rows) and for each entry structure (Id table entry, Sorted index entry, Byte table entry, Merge table entry, Special token entry, Class table head, Class range); Sorted_Index ordering with the prefix rule; Merge_Table sort key; `ignore_merges` meaning; `EXPECTED_PATTERN`; which construct each Class_Table and Contraction_Letter_Set answers and the four literal code points; the probe strings and cross-check probes; encoding and length lookup of each variable-length section
    - _Requirements: 15.1, 15.3, 15.6, 15.7, 11.6, 12.4_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -c "from tools.tokenizer_format import EXPECTED_PATTERN as p; print(p in open('docs/tokenizer-format.md', encoding='utf-8').read())"` → last line `True`

  - [x] 10.5 Write `tools/inspect_tokenizer.py` and the `inspect-tokenizer` target
    - Header fields, `section <name> entries=<n> offset=<o> length=<l>`, `sorted[<k>] id=<id> bytes=<hex>` for k 0 to 4, `class <name> ranges=<n>`, `contraction <letter> code_points=<n>`; `INSPECT: error: <path>: <check> (<section>)` and exit 1 on failure
    - _Requirements: 13.4, 13.5_
    - Gate: `make inspect-tokenizer` → last line starts with `contraction v code_points=`

  - [x] 10.6 Write the vocabulary round-trip property test (vocab part) in `tests/python/test_tokenizer_vocab.py`
    - All 128,256 ids through the Tokenizer_Reader: id table bounds and lengths, Regular_Token bytes through the GPT-2 table equal `tokenizer.json`, special entries equal `added_tokens` content; first offending id printed on failure
    - **Property 8: Tokenizer vocabulary round trip** (vocab part)
    - **Validates: Requirements 10.3, 10.4, 11.5, 13.1**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_vocab.py` → last line `TOKENIZER-VOCAB TESTS: all passed`

  - [x] 10.7 Add the Sorted_Index and byte table property test to `tests/python/test_tokenizer_vocab.py`
    - **Property 9: Sorted_Index and byte table lookups**
    - **Validates: Requirements 10.5, 10.6**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_vocab.py` → last line `TOKENIZER-VOCAB TESTS: all passed`

  - [x] 10.8 Add the malformed-input property test to `tests/python/test_tokenizer_vocab.py`
    - The design's mutation catalogue, position chosen with `random.Random(20241102)`, converter run as a subprocess with `--source` and `--out` in a temp dir; affected item printed, non-zero exit, temp dir listing and a pre-placed existing file unchanged
    - **Property 14: Tokenizer_Converter rejects malformed input without writing**
    - **Validates: Requirements 10.7, 10.9, 11.7, 11.8, 11.9, 11.10**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_vocab.py` → last line `TOKENIZER-VOCAB TESTS: all passed`

  - [x] 10.9 Write the Merge_Table invariant property test in `tests/python/test_tokenizer_merges.py`
    - Rank, sort-order and concatenation invariants over every entry, failure output as in criterion 13 (position, rank, ids, hex bytes); notation independence with small synthetic vocabularies through `build`
    - **Property 10: Merge_Table invariants and independence from the merge notation**
    - **Validates: Requirements 11.1, 11.2, 11.3, 11.4, 11.12, 11.13, 13.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_merges.py` → last line `TOKENIZER-MERGES TESTS: all passed`

  - [x] 10.10 Add the merge defect property test to `tests/python/test_tokenizer_merges.py`
    - In-memory copies only: swapped ranks, swapped adjacent entries, replaced result id; each defect reported by its own check, file unmodified
    - **Property 11: Each Merge_Table check catches its own defect**
    - **Validates: Requirements 11.13, 11.14**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_merges.py` → last line `TOKENIZER-MERGES TESTS: all passed`

  - [x] 10.11 Write the class table well-formedness property test in `tests/python/test_class_tables.py`
    - **Property 12: Class tables are well formed**
    - **Validates: Requirements 12.1, 12.2, 12.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_class_tables.py` → last line `CLASS-TABLES TESTS: all passed`

  - [x] 10.12 Add the class agreement property test to `tests/python/test_class_tables.py`
    - Re-measure with `classprobe` over all 1,112,064 scalars and compare with the tables from the Tokenizer_Reader; `cross_check` rows; first 20 disagreements as `U+XXXX <class> file=<0/1> tokenizers=<0/1>` plus the total; U+0020 removed from an in-memory whitespace copy must be reported
    - **Property 13: Class tables agree with the pinned pre-tokenizer (model-based)**
    - **Validates: Requirements 12.4, 12.5, 12.6, 12.7**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_class_tables.py` → last line `CLASS-TABLES TESTS: all passed`

  - [x] 10.13 Write the reader round-trip property test (reader part) in `tests/python/test_tokenizer_reader.py`
    - Round trip of criterion 13.3 (token strings, special texts, merges by rank pair for pair, `ignore_merges`, regex bytes); SHA-256 before open equals after close
    - **Property 8: Tokenizer vocabulary round trip** (reader part)
    - **Validates: Requirements 10.4, 11.6, 13.1, 13.3, 13.6, 13.7**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_reader.py` → last line `TOKENIZER-READER TESTS: all passed`

  - [x] 10.14 Add the corrupted-file property test to `tests/python/test_tokenizer_reader.py`
    - Corrupted copies of the 8 MB file in a temp dir, one per check in `READER_CHECKS` and per affected section (seed `20241102`); expected check and section named, no data returned
    - **Property 15: The Tokenizer_Reader rejects corrupted files by check and section**
    - **Validates: Requirements 13.2, 13.6, 13.7**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_reader.py` → last line `TOKENIZER-READER TESTS: all passed`

  - [x] 10.15 Add the in-process build determinism check to `tests/python/test_tokenizer_reader.py`
    - Repeated `tokenizer_format.build` on the same input returns identical bytes, and those bytes equal the file on disk
    - **Property 21: Conversion is deterministic** (in-process part; the cross-process part is 12.2)
    - **Validates: Requirements 14.2, 14.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_reader.py` → last line `TOKENIZER-READER TESTS: all passed`

- [x] 11. Checkpoint: download, config, weight and tokenizer gates
  - Run the gates of 6.2, 6.4, 7.2, 7.4, 8.2, 9.5, 9.6, 9.8, 9.10, 10.5, 10.6, 10.9, 10.11, 10.13 and `make lint`, and show their last lines and exit codes.
  - Ensure all tests pass, ask the user if questions arise.

- [x] 12. Conversion orchestration, determinism and interruption
  - [x] 12.1 Write `scripts/convert.sh` and the phony `convert` target
    - Missing Checkpoint files named, then `CONVERT: run 'make download' first`; `mkdir -p models/cobotron`; check-config, convert-weights, convert-tokenizer in order, `CONVERT: step <name> failed` on the first failure; `<path> <sha256>` per output; `CONVERT: done`
    - Check `df -B1 models` shows at least 10 GB free before the run
    - _Requirements: 14.1, 14.8, 14.9, 6.8_
    - Gate: `make convert` → last line `CONVERT: done`

  - [x] 12.2 Write the convert determinism test `tests/integration/convert-determinism.sh`
    - Run 1 with `TZ=UTC LC_ALL=C`, record SHA-256 and inode of both files; run 2 with `TZ=Pacific/Auckland LC_ALL=C.UTF-8` inside `unshare --user --map-root-user --uts` with a random `cobotron-det-host-…` host name; inodes changed, hashes equal, the fake host name, the real `hostname` (if at least 6 bytes) and `$PWD` absent from the first 19,200 bytes of the Weight_File and from the whole Tokenizer_File; failures name the file, the check and both hashes
    - **Property 21: Conversion is deterministic**
    - **Validates: Requirements 14.1, 14.2, 14.3, 14.4, 14.5**
    - Gate: `tests/integration/convert-determinism.sh` → last line `CONVERT-DETERMINISM TESTS: all passed`

  - [x] 12.3 Write the convert interruption test `tests/integration/convert-interrupt.sh`
    - Hash `weights.bin`; start `tools.convert_weights` in the background; poll until `.weights.bin.tmp-*` exceeds 256 MiB; `kill -TERM`; assert status 143, no temp file, same hash; run with `COBOTRON_FAKE_FREE_BYTES=$((size - 1))`: non-zero exit, both byte counts printed, no temp file during or after, same hash; run `tests/python/check_atomic.py` and require `CHECK-ATOMIC: ok`
    - **Property 7: Atomic output never leaves a partial file** (real converter part)
    - **Validates: Requirements 14.6, 14.7, 14.10, 14.11**
    - Gate: `tests/integration/convert-interrupt.sh` → last line `CONVERT-INTERRUPT TESTS: all passed`

- [x] 13. Format documentation test
  - [x] 13.1 Write the documentation consistency property test `tests/python/test_format_docs.py`
    - Parse the six-column table under each structure heading in both Format_Docs; compare with the Field lists in both directions; byte coverage exactly once; type legend covers every type name; tensor shapes and the 15-name check order against `canonical_tensors()` and `CHECK_ORDER`; worked Header_Checksum examples recomputed; in-memory table and check-order mutations each reported with position and both names; imports only stdlib and `tools.*_format`, never opens `models/`
    - **Property 22: Format_Docs tables match the code layout and cover every byte**
    - **Validates: Requirements 15.1, 15.2, 15.4, 15.5, 15.6, 15.7, 15.8, 9.8**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_format_docs.py` → last line `FORMAT-DOCS TESTS: all passed`

- [x] 14. Checkpoint: conversion and documentation gates
  - Run the gates of 12.1, 12.2, 12.3 and 13.1, and show their last lines and exit codes.
  - Ensure all tests pass, ask the user if questions arise.

- [ ] 15. Reference fixtures
  - [x] 15.1 Write `tools/tokenizer_cases.json` and the tokenizer part of `tools/make_fixtures.py`
    - The 24 starting cases of the design in eight categories; no `128256`, `500000` or `128006` in the file
    - `serialize`, `write_fixture` (refuse-on-difference with field paths, else `atomic_output`), case-source validation (all rules of Requirement 17 criteria 1 and 8), pretokens by longest Special_Token match then the full pre-tokenizer, ids, decoded text, byte-exact decode check for cases without Special_Token text; `main` with `--out-dir` and `--only acceptance|tokenizer`
    - Writes `tests/fixtures/tokenizer-cases.json` only by running the tool
    - _Requirements: 17.1, 17.2, 17.3, 17.5, 17.8, 16.10_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.make_fixtures --only tokenizer` → last line `FIXTURES: tokenizer-cases.json (24 cases)`

  - [x] 15.2 Write the Tokenizer_Fixture invariant property test in `tests/python/test_tokenizer_fixture.py`
    - Regenerate with `--only tokenizer --out-dir <tmp>` and compare bytes with the committed file; check criteria 1, 2, 6 and 7 per case, failures with check and case index
    - **Property 25: Tokenizer_Fixture invariants**
    - **Validates: Requirements 17.2, 17.3, 17.4, 17.6, 17.7**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_fixture.py` → last line `TOKENIZER-FIXTURE TESTS: all passed`

  - [x] 15.3 Add the case source validation property test to `tests/python/test_tokenizer_fixture.py`
    - Seeded (`20241102`) single-rule violations on temp copies of the case list, run with `--out-dir <tmp>` holding a copy of the committed fixture: the rule named with case index or category, non-zero exit, fixture copy unchanged
    - **Property 26: Tokenizer case source validation**
    - **Validates: Requirements 17.1, 17.8**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_fixture.py` → last line `TOKENIZER-FIXTURE TESTS: all passed`

  - [x] 15.4 Write the acceptance part of `tools/make_fixtures.py` and the `fixtures` target
    - Lock check of the three files before importing torch; torch thread settings and deterministic algorithms; `AutoTokenizer`, `no chat template` refusal; `apply_chat_template` with `date_string="26 Jul 2024"`; the four prompt checks plus the `Today Date` line; float32 eager model with dtype check; `argmax_lowest` greedy loop with KV cache, stop on the `generation_config.json` EOS list, refusal after 128 tokens; `model.generate` self-check; `answer_text` via `tokenizers`; fixture dict per the schema; `write_fixture`; `FIXTURES: acceptance.json (<n> prompt ids, <m> answer ids)`
    - `make fixtures` runs acceptance then tokenizer; report the measured prompt id count to the user (`roadmap.md` expects 42; M1 records it, it does not assert it)
    - _Requirements: 16.1, 16.2, 16.3, 16.4, 16.5, 16.6, 16.8, 16.9, 16.10_
    - Gate: `make fixtures` → last line `FIXTURES: tokenizer-cases.json (24 cases)`, with the line before it `FIXTURES: acceptance.json (<n> prompt ids, <m> answer ids)`

  - [x] 15.5 Write the greedy tie-break property test in `tests/python/test_acceptance_fixture.py`
    - Every Requirement 16 criterion 5 field present and consistent: `prompt_id_count == len(prompt_ids)`, `prompt_ids[0] == BOS_ID`, `stop_id` in the EOS list, `answer_text` equals the `tokenizers` decode, hashes equal the Checkpoint files
    - **Property 23: Greedy choice takes the lowest id among maxima**
    - **Validates: Requirements 16.4, 16.5**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_acceptance_fixture.py` → last line `ACCEPTANCE-FIXTURE TESTS: all passed`

  - [x] 15.6 Add the serialization and no-clobber property test to `tests/python/test_acceptance_fixture.py`
    - All work in temp dirs; committed fixtures never touched
    - **Property 24: Fixture serialization is canonical and write_fixture never clobbers**
    - **Validates: Requirements 16.7, 16.10**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_acceptance_fixture.py` → last line `ACCEPTANCE-FIXTURE TESTS: all passed`

  - [x] 15.7 Write `tests/integration/fixtures-determinism.sh` and the `test-fixtures-determinism` target
    - `make fixtures` twice in place, SHA-256 of `acceptance.json` after each, both exits 0 and equal hashes; on failure print the failing run's output or both hashes
    - _Requirements: 16.7_
    - Gate: `make test-fixtures-determinism` → last line `FIXTURES-DETERMINISM TESTS: all passed`

- [x] 16. Repository hygiene
  - [x] 16.1 Write `tests/integration/repo-hygiene.sh` and stage the M1 files
    - `git check-ignore` for the eight paths; `git ls-files --error-unmatch` for both fixtures, `checkpoint-lock.json`, `requirements.lock`, both Format_Docs and `ruff.toml`; index scan for `models/`, `build/`, `.venv/`, `.hf_token` and files over 1,048,576 bytes (`git ls-files -s` with `git cat-file -s`); token search with `git grep --cached -l -F -e "$token"` printing paths only
    - Stage the M1 files by name with `git add` (no commit); confirm `git diff --cached --name-only` lists nothing under `models/`, `build/` or `.venv/`
    - _Requirements: 19.1, 19.2, 19.3, 19.4, 19.5_
    - Gate: `tests/integration/repo-hygiene.sh` → last line `REPO-HYGIENE TESTS: all passed`

- [x] 17. Test runner and target listing
  - [x] 17.1 Write `scripts/run-tests.sh` and the `test` target
    - Preconditions with `TEST: missing <item>: run 'make <target>'` and exit before any test; the 16-entry test table in the design's order; logs in `build/test-logs/<name>.log` streamed to the terminal; pass requires exit 0, exact last non-empty line and no line starting with `SKIP`; `<name>: passed|FAILED` and continue; `git status --porcelain tests/fixtures/` check as `fixtures-unchanged`; `M1 TESTS: all passed` or `M1 TESTS: FAILED: <names>`
    - _Requirements: 18.2, 18.3, 18.4, 18.5, 18.6_
    - Gate: `make test` → last line `M1 TESTS: all passed`

  - [x] 17.2 Complete and verify the `make help` listing
    - Every target from the design table carries a `## description` of at most 80 characters; every listed target is a real rule
    - _Requirements: 18.1_
    - Gate: `make -s help && for t in $(make -s help | awk '{print $1}'); do make -n "$t" >/dev/null || echo "HELP: bad $t"; done; echo "HELP: all targets defined"` → last line `HELP: all targets defined`, with no `HELP: bad` line and the listing covering `bootstrap venv venv-check toolchain-check download check-config convert inspect-weights inspect-tokenizer fixtures lint test test-fixtures-determinism`

- [ ] 18. Milestone gate and commit
  - [x] 18.1 Run the M1 milestone gate
    - Check `df -B1 models` shows at least 10 GB free; run `tests/integration/convert-determinism.sh` (two `make convert` runs, identical hashes), `test -f tests/fixtures/acceptance.json && echo "ACCEPTANCE FIXTURE: present"`, then `make test`; show the last lines and exit codes of all three
    - If any stage fails, fix the earliest failing stage first; never edit a fixture or loosen a check
    - _Requirements: 14.2, 14.4, 16.5, 18.2, 18.6_
    - Gate: `tests/integration/convert-determinism.sh && test -f tests/fixtures/acceptance.json && make test` → last line `M1 TESTS: all passed`

  - [-] 18.2 Commit the milestone
    - `git add` the M1 files by name; confirm `git diff --cached --name-only | grep -E '^(models|build|\.venv)/'` prints nothing; commit with `feat(m1): toolchain, checkpoint download, binary conversion and reference fixtures`; do not push
    - _Requirements: 19.3_
    - Gate: `git log -1 --format=%s` → last line `feat(m1): toolchain, checkpoint download, binary conversion and reference fixtures`

## Notes

- No sub-task is marked optional. Every test sub-task is either part of the M1_Test_Suite that `make test` runs (Requirement 18.2) or the gate of its own task (bootstrap cases, venv check, lint cases, toolchain mismatch, download plan, fixtures determinism), so none can be skipped.
- Each property sub-task carries a comment tag `# Feature: m1-toolchain-conversion, Property <n>: <title>` in its test function and uses the shared `PBT` settings from `tests/python/harness.py`.
- Property 8 and Property 21 are split across two drivers each, as in the design's driver table; Property 7 has a small-file part (8.2) and a real-converter part (12.3).
- Tasks 6.3, 2.1 and 15.4 need network access or several GB of RAM; their results are reported to the user (which sources were locked, any pin changes, the measured prompt id count).
- `tests/fixtures/*.json` are written only by `tools/make_fixtures.py`. A fixture that disagrees with a fresh generation is refused, never overwritten; regenerating on purpose means deleting the file first, which is the user's decision.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["1.3", "2.1"] },
    { "id": 3, "tasks": ["2.2"] },
    { "id": 4, "tasks": ["2.3", "3.1"] },
    { "id": 5, "tasks": ["3.2", "4.1"] },
    { "id": 6, "tasks": ["4.2", "6.1"] },
    { "id": 7, "tasks": ["6.2", "6.3"] },
    { "id": 8, "tasks": ["6.4"] },
    { "id": 9, "tasks": ["6.5", "7.1"] },
    { "id": 10, "tasks": ["6.6", "7.2"] },
    { "id": 11, "tasks": ["7.3", "8.1"] },
    { "id": 12, "tasks": ["7.4", "8.2", "9.1"] },
    { "id": 13, "tasks": ["9.2", "9.3"] },
    { "id": 14, "tasks": ["9.4"] },
    { "id": 15, "tasks": ["9.5", "9.6", "9.8"] },
    { "id": 16, "tasks": ["9.7", "9.9", "9.10"] },
    { "id": 17, "tasks": ["9.11", "10.1"] },
    { "id": 18, "tasks": ["9.12", "10.2"] },
    { "id": 19, "tasks": ["10.3"] },
    { "id": 20, "tasks": ["10.4", "10.5", "10.6", "10.9", "10.11", "10.13"] },
    { "id": 21, "tasks": ["10.7", "10.10", "10.12", "10.14"] },
    { "id": 22, "tasks": ["10.8", "10.15"] },
    { "id": 23, "tasks": ["12.1"] },
    { "id": 24, "tasks": ["12.2", "13.1"] },
    { "id": 25, "tasks": ["12.3", "15.1"] },
    { "id": 26, "tasks": ["15.2", "15.4"] },
    { "id": 27, "tasks": ["15.3", "15.5"] },
    { "id": 28, "tasks": ["15.6", "15.7"] },
    { "id": 29, "tasks": ["16.1"] },
    { "id": 30, "tasks": ["17.1"] },
    { "id": 31, "tasks": ["17.2"] },
    { "id": 32, "tasks": ["18.1"] },
    { "id": 33, "tasks": ["18.2"] }
  ]
}
```
