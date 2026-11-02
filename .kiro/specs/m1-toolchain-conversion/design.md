# Design Document: M1 toolchain, download, conversion and fixtures

## Overview

M1 gets a fresh Ubuntu 24.04 machine to the point where COBOL can start on the model. It does four things:

1. It checks and installs the toolchain (`make bootstrap`, `make venv`, `make toolchain-check`).
2. It downloads the pinned checkpoint and checks it against `tech.md` (`make download`, `make check-config`).
3. It converts the checkpoint into two little-endian binary files that GnuCOBOL can `mmap` and read with `BINARY-LONG`, `BINARY-DOUBLE UNSIGNED`, `COMP-2` and `PIC X` items at naturally aligned offsets (`make convert`):
   - `models/cobotron/weights.bin` (Weight_File), 4,943,276,800 bytes;
   - `models/cobotron/tokenizer.bin` (Tokenizer_File), about 8 MB.
4. It records the reference fixtures from transformers and tokenizers (`make fixtures`).

The gate is `make convert` twice giving identical files, and `tests/fixtures/acceptance.json` existing. `make test` runs the M1_Test_Suite and prints `M1 TESTS: all passed`.

Main decisions, each explained in its section:

- **Single source of truth for layouts.** Every binary structure is a list of `Field` records in `tools/weight_format.py` or `tools/tokenizer_format.py`. The converters pack from it, the readers unpack from it, and the documentation consistency test compares the Markdown tables in `docs/` with it.
- **The weight converter does not use torch.** It parses the safetensors header with the stdlib and widens bfloat16 to float32 with a numpy bit shift (`u16 << 16`). The weight content test uses `torch.Tensor.float()`. That makes the test an independent check of the converter. It also keeps peak memory at about 200 MB, because the converter streams 64 MB chunks.
- **Two checksums.** The Header_Checksum is an Adler-style pair of sums modulo 2^31 − 1, packed into a u64, over the 19,200 header and directory bytes. COBOL in M3 can compute it with additions and one compare per byte. No intermediate value reaches 2^32, so the result never depends on how GnuCOBOL handles 64-bit overflow. The M3 Weight_Loader checks only this one, at every start. The Payload_Checksum is the SHA-256 of the 4.9 GB tensor data region. Only the Python Weight_Reader and the tests check it (Requirement 7 criteria 12 and 13).
- **Class tables come from probing the pinned `tokenizers` pre-tokenizer.** Python's `unicodedata` is not used. M4 has to match `tokenizers` id for id, so its regex engine is the source of truth, including its Unicode version.
- **Property tests use `hypothesis` (listed in `tech.md`, pinned in `requirements.lock`) for generated inputs.** Properties over the one real checkpoint are checked exhaustively in plain Python, which is stronger than sampling: all 146 tensors, all 128,256 ids, all merges and all 1,112,064 scalar values.
- **`make convert` always regenerates both files.** The target is phony. There is no up-to-date check that could hide a nondeterministic converter.

### Research findings that shape the design

- The safetensors format is an 8-byte little-endian header length, a JSON header that maps each name to `dtype`, `shape` and `data_offsets` (relative to the end of the header), then raw row-major data ([safetensors format](https://github.com/huggingface/safetensors#format)). The stdlib can parse it, so the converter needs no torch.
- Converting bfloat16 to float32 means putting the 16 bits in the high half of a 32-bit word (`torch`'s `c10::BFloat16` does exactly this). A numpy `astype(uint32) << 16` gives the same bit pattern for every value, including NaN payloads.
- PEP 440 ignores a candidate's local version label when the specifier has none, so `torch==2.6.0` is satisfied by `2.6.0+cpu` ([PEP 440, version matching](https://peps.python.org/pep-0440/#version-matching)). The design still installs torch in a separate step from the CPU index (see Python environment), so the result does not depend on how pip ranks the two indexes.
- `pip freeze` leaves out `pip`, `setuptools` and `wheel` unless given `--all`. On Python 3.12, torch 2.6.0 depends on `setuptools`, and a 3.12 venv does not include it. The lock is therefore produced with `pip freeze --all`, with `pip` removed afterwards.
- A gated repository without granted access fails with `GatedRepoError`. An invalid token fails with HTTP 401. A stalled connection makes `requests` raise `ReadTimeout` once the read timeout runs out. `huggingface_hub.file_download.http_get` retries and resumes after read timeouts, which could stretch a 60-second stall into several minutes. The Downloader therefore uses `huggingface_hub` for URLs, headers and error classification, but runs its own streaming loop with `timeout=(10, 60)` and no retry.
- `chat_template.jinja` exists in the local checkpoint directory, but it is not a Checkpoint file. transformers 4.48.3 reads the template from the `chat_template` key in `tokenizer_config.json` (54,669 bytes locally, which is the expected size with the template included). If the key is missing, Requirement 16 criterion 3 makes `make fixtures` fail loudly. The design adds no fallback.
- `hashlib.sha256` on this machine (12 cores, CPU with SHA extensions) hashes about 1.7 GB/s from memory in 64 MiB chunks. A full Payload_Checksum over 4,943,257,600 bytes therefore takes about 3 s of hashing, about 3 to 5 s with the file in page cache, and up to about 8 s from a cold NVMe read.
- Free space on `/home` is 18 to 19 GB. One `make convert` briefly needs about 10 GB: the old 4.9 GB file plus the 4.9 GB temporary file, until the rename. RAM is 16 GB. The fixture generator's float32 model needs about 5 GB plus about 2.5 GB of bf16 page cache.

## Architecture

```mermaid
flowchart LR
  subgraph setup[Setup]
    B[make bootstrap<br/>scripts/bootstrap.sh] --> V[make venv<br/>scripts/venv.sh]
    B --> T[make toolchain-check<br/>build/test-toolchain]
  end
  V --> D[make download<br/>tools/download.py]
  D --> CK[make check-config<br/>tools/check_config.py]
  subgraph convert[make convert: scripts/convert.sh]
    CK --> WC[tools/convert_weights.py] --> TC[tools/convert_tokenizer.py]
  end
  WC --> WB[(models/cobotron/weights.bin)]
  TC --> TB[(models/cobotron/tokenizer.bin)]
  D --> FX[make fixtures<br/>tools/make_fixtures.py]
  FX --> AF[(tests/fixtures/acceptance.json)]
  FX --> TF[(tests/fixtures/tokenizer-cases.json)]
  WB --> WR[tools/weight_format.py<br/>Weight_Reader]
  TB --> TR[tools/tokenizer_format.py<br/>Tokenizer_Reader]
  WR --> TEST[make test<br/>scripts/run-tests.sh]
  TR --> TEST
  AF --> TEST
  TF --> TEST
```

### Files added in M1

```text
Makefile
requirements.in              top-level pins (input to the lock)
requirements.lock            Pinned_Requirements (every package, ==)
ruff.toml                    Linter configuration
checkpoint-lock.json         Checkpoint_Lock
cobol/                       (empty in M1; runtime programs start in M2)
tools/__init__.py
tools/constants.py           Architecture_Constants (the only file with the numbers)
tools/checkpoint.py          checkpoint paths, file list, lock loading, sha256
tools/atomic.py              temp file + fsync + rename, signal cleanup, free space
tools/venv_check.py          make venv-check (stdlib only)
tools/download.py            Downloader
tools/lock_checkpoint.py     one-time tool that writes checkpoint-lock.json
tools/check_config.py        Config_Checker
tools/weight_format.py       Weight_File layout, checksum, Weight_Reader
tools/convert_weights.py     Weight_Converter
tools/inspect_weights.py     Weight_Inspector
tools/byte_level.py          GPT-2 byte-to-unicode table
tools/classprobe.py          character class probes (shared by converter and test)
tools/tokenizer_format.py    Tokenizer_File layout, Tokenizer_Reader
tools/convert_tokenizer.py   Tokenizer_Converter
tools/inspect_tokenizer.py   Tokenizer_Inspector
tools/make_fixtures.py       Fixture_Generator
tools/tokenizer_cases.json   input texts and categories for the Tokenizer_Fixture
scripts/bootstrap.sh
scripts/venv.sh
scripts/freeze-requirements.sh
scripts/convert.sh
scripts/run-tests.sh
tests/cobol/test-toolchain.cob
tests/python/harness.py
tests/python/synthetic_weights.py   sparse full-size Weight_Files for the reader test
tests/python/test_*.py       one driver per requirement (see Testing Strategy)
tests/integration/*.sh
tests/fixtures/acceptance.json
tests/fixtures/tokenizer-cases.json
docs/weight-format.md
docs/tokenizer-format.md
```

`.gitignore` gains `.ruff_cache/` and `.hypothesis/`. The other ignore rules that Requirement 19 needs are already there.

### Process conventions

- Every Python entry point runs as `.venv/bin/python -m tools.<module>` from the repository root, with `PYTHONPATH=$(CURDIR)`. Test drivers run as `.venv/bin/python tests/python/test_x.py`.
- The Makefile exports `PYTHONPYCACHEPREFIX=$(CURDIR)/build/pycache`, so no `__pycache__` appears under `tools/` or `tests/`. This matters for two checks. The grep check of Requirement 6 criterion 7 would otherwise match compiled `.pyc` files, and the SHA-256 check of Requirement 4 criterion 2 covers every file under `tools/` and `tests/python/`.
- Exit codes: 0 means success, 1 means a check or validation failed, 2 means a usage error, 130 means SIGINT and 143 means SIGTERM. Messages go to stdout. Python tracebacks are caught at the top of each entry point and turned into a one-line error, except in the test drivers, where a traceback counts as a failure.

## Components and Interfaces

### Makefile

Variables: `PY := .venv/bin/python`, `COBC := cobc`, `COBFLAGS := -x -free -fstatic-call`, `CONFIG ?=` (Requirement 6 criterion 1), `LINT_DIRS := tools tests/python`.

Each target carries a `## description` comment, and `make help` prints these with `awk`. Every listed target is a real rule.

| Target | Runs | Final line on success |
| --- | --- | --- |
| `help` | `awk` over the Makefile | (one line per target) |
| `bootstrap` | `scripts/bootstrap.sh` (stdin passed through) | `BOOTSTRAP: all packages present` |
| `venv` | `scripts/venv.sh` | `VENV CHECK: ok` or `VENV: up to date` |
| `venv-check` | `$(PY) -m tools.venv_check` (prints `VENV CHECK: FAILED` itself if `.venv/` is missing) | `VENV CHECK: ok` |
| `toolchain-check` | builds `build/test-toolchain`, runs it with `OPENBLAS_NUM_THREADS=1` and then `=4` | `TOOLCHAIN TESTS: all passed` |
| `download` | `$(PY) -m tools.download` | `DOWNLOAD: checkpoint present, skipped` or `DOWNLOAD: done (source: …)` |
| `check-config` | `$(PY) -m tools.check_config [--config $(CONFIG)]` | `CONFIG CHECK: all constants match` |
| `convert` (phony, always regenerates) | `scripts/convert.sh` | `CONVERT: done` |
| `inspect-weights` | `$(PY) -m tools.inspect_weights` | last tensor line (`145 norm …`) |
| `inspect-tokenizer` | `$(PY) -m tools.inspect_tokenizer` | last summary line |
| `fixtures` | `$(PY) -m tools.make_fixtures` | `FIXTURES: tokenizer-cases.json (<k> cases)` after the acceptance line |
| `lint` | ruff version check, `ruff check --no-fix`, `ruff format --check` | `LINT: ok` |
| `test` | `scripts/run-tests.sh` | `M1 TESTS: all passed` |
| `test-fixtures-determinism` | `tests/integration/fixtures-determinism.sh` | `FIXTURES-DETERMINISM TESTS: all passed` |

`build/test-toolchain` is a file rule that depends on `tests/cobol/test-toolchain.cob`. It runs `$(COBC) $(COBFLAGS) -o $@ $< -lopenblas`. If cobc fails, make stops before the run step and shows cobc's diagnostics unchanged (Requirement 2 criterion 5). The only compiler input is the `.cob` file.

`make lint` (Requirement 4):

1. Read the ruff pin from `requirements.lock`. If `.venv/bin/ruff` is missing, print `LINT: expected ruff <v>` and `LINT: venv missing`. If its `--version` differs, print `LINT: expected ruff <v>` and `LINT: installed ruff <w>`. Either way, exit 1 and run neither mode.
2. Run `ruff check --no-fix --config ruff.toml $(LINT_DIRS)` and remember its status.
3. Run `ruff format --check --config ruff.toml $(LINT_DIRS)` and remember its status.
4. Print `LINT: check failed` and/or `LINT: format-check failed` for the modes that failed. Print `LINT: ok` only if both passed.

Neither mode writes files. Ruff's cache goes to `.ruff_cache/` at the repository root, which is git-ignored and outside the linted directories.

`ruff.toml`:

```toml
target-version = "py312"
line-length = 100
[lint]
select = ["E", "F", "W", "I", "B", "UP"]
```

`ruff check --show-settings tools/constants.py` then reports `target_version = Py312` (Requirement 4 criterion 6).

### Bootstrap_Script (`scripts/bootstrap.sh`, Requirement 1)

POSIX `sh` plus `bash` features (`set -u`, arrays), with no external dependencies beyond coreutils and dpkg.

1. **OS check.** Read `${COBOTRON_OS_RELEASE:-/etc/os-release}`. If the file is absent, or `ID` is not `ubuntu`, or `VERSION_ID` is not `24.04`, print exactly one line, `BOOTSTRAP: warning: expected ubuntu 24.04, found ID=<id> VERSION_ID=<v>` (or `… /etc/os-release absent`), and continue. Only tests set the override variable.
2. **Package check.** For each Required_Package, in the order `gnucobol3 libopenblas-dev python3.12 python3.12-venv gcc make`, run `dpkg-query -W -f='${Status}' <pkg>` and compare the output with `install ok installed`.
3. **All present.** Print `cobc: <first line of cobc --version>`, `libopenblas-dev: <dpkg-query -W -f='${Version}'>` and `python3.12: <python3.12 --version>`, then `BOOTSTRAP: all packages present`, and exit 0.
4. **Missing packages.** Print `BOOTSTRAP: missing: <names in order>` and `BOOTSTRAP: command: sudo apt-get install -y <missing>`.
   - If `[ -t 0 ]` is false, exit 1.
   - Otherwise prompt `Install now with sudo? [y/N] ` and `read -r`. An answer other than `y` or `Y`, or end of input, prints `BOOTSTRAP: not installed; run the command above manually` and exits 1.
5. **After `y`.** Run the command. On a non-zero status, or if a package is still missing at the re-check, print `BOOTSTRAP: still missing: <names>` and exit 1. Otherwise continue with step 3.

`sudo`, `apt-get` and `dpkg-query` are looked up on `PATH`, so a test can put stubs in front of them.

### Python environment (`scripts/venv.sh`, `tools/venv_check.py`, Requirement 3)

**`requirements.in`** holds the top-level pins:

- From `tech.md`: `torch==2.6.0`, `transformers==4.48.3`.
- Chosen for M1: `tokenizers==0.21.0` (transformers 4.48.3 requires `>=0.21,<0.22`), `safetensors==0.5.2`, `numpy==2.2.3`, `huggingface_hub==0.28.1`, `ruff==0.9.6`, `hypothesis==6.125.3`.

These are the newest releases before transformers 4.48.3's successor that satisfy its constraints. If one turns out not to exist, the freeze task takes the nearest release that does, and the user sees the change in the lock diff.

**`scripts/freeze-requirements.sh`** is a one-time and on-demand step, not part of `make venv`:

1. Create `build/freeze-venv` with `python3.12`.
2. `pip install --index-url https://download.pytorch.org/whl/cpu torch==2.6.0`.
3. `pip install -r requirements.in`.
4. `pip freeze --all | grep -v '^pip=='`, with the `+cpu` label removed from torch, written in sorted order to `requirements.lock`.

The lock has one `name==version` per line and no index options.

**`scripts/venv.sh`**:

- `python3.12` not on `PATH`: print `VENV: error: python3.12 not found` and exit 1.
- `.venv/` absent:
  1. `python3.12 -m venv .venv`
  2. `.venv/bin/pip install --no-deps --index-url https://download.pytorch.org/whl/cpu torch==<pin>`
  3. `.venv/bin/pip install --no-deps -r build/requirements-no-torch.txt` (the lock without its torch line)
  4. `.venv/bin/pip check`
  5. `make venv-check`

  `--no-deps` makes the installed set exactly the lock, and `pip check` confirms the set is consistent. If any step fails, print `VENV: error: step <n> (<description>) failed`, delete `.venv/` and exit 1.
- `.venv/` present: run `tools.venv_check`. If it passes, print `VENV: up to date` and exit 0. Otherwise print its mismatch lines, run steps 2 to 4 against the existing venv, then `pip uninstall -y <pkg>` for each extra package reported. The first uninstall failure prints `VENV: error: uninstall <pkg> failed` and exits 1. If every step succeeds, run `venv_check` again and exit with its status.

**`tools/venv_check.py`** uses the stdlib only (`importlib.metadata`). It must run inside the venv, but must not import anything that the venv may lack, apart from torch for the CUDA check.

- `compare(lock: dict[str, str], installed: dict[str, str]) -> list[Mismatch]` is a pure function. Names are normalised with PEP 503 rules. A `+cpu` label on torch is stripped before comparing. `pip` is ignored.
- `main()`:
  1. Print `python <x.y.z>` and the versions of torch, transformers, tokenizers, safetensors, numpy and ruff.
  2. Check that `sys.version_info[:2] == (3, 12)`.
  3. Run `compare`.
  4. Import torch and require `torch.version.cuda is None`.
  5. Print one line per mismatch, `MISMATCH <name> pinned=<v|not pinned> installed=<v|missing>`, then `VENV CHECK: ok` or `VENV CHECK: FAILED`.

### Toolchain_Test (`tests/cobol/test-toolchain.cob`, Requirement 2)

The test computes `y = alpha*A*x + beta*y` with A row-major, M = 3 rows and K = 4 columns. Every value is a small dyadic rational, so each product and partial sum is exact in float32, whatever order or FMA use OpenBLAS picks.

```text
A = [ 1  2  3  4 ]     x = [ 1, -1, 0.5, 2 ]     alpha = 0.5
    [ 5  6  7  8 ]     y0 = [ 1, -3, 0.25 ]      beta  = -2
    [ 9 10 11 12 ]
A x            = [ 8.5, 18.5, 28.5 ]
alpha A x      = [ 4.25, 9.25, 14.25 ]
beta y0        = [ -2, 6, -0.5 ]
expected y     = [ 2.25, 15.25, 13.75 ]
```

The call follows the column-major rule in `tech.md`. The row-major 3x4 matrix is a column-major 4x3 matrix with leading dimension 4:

```cobol
CALL "sgemv_" USING BY REFERENCE TT-TRANS-T TT-ROWS-CM TT-COLS-CM
                    TT-ALPHA TT-A TT-LDA TT-X TT-INCX
                    TT-BETA TT-Y TT-INCY
              RETURNING OMITTED
END-CALL
```

Here `TT-TRANS-T` is `"T"`, `TT-ROWS-CM` = 4 (K), `TT-COLS-CM` = 3 (M) and `TT-LDA` = 4. Then `PERFORM VARYING TT-I FROM 1 BY 1 UNTIL TT-I > 3` compares `TT-Y-EL(TT-I)` with `TT-EXP-EL(TT-I)`. Each difference is shown as `MISMATCH y(<i>) expected <e> actual <a>`. If any differ, the program sets `MOVE 1 TO RETURN-CODE` and stops. Otherwise it prints `TOOLCHAIN TESTS: all passed` and stops with `MOVE 0 TO RETURN-CODE`.

This file calls OpenBLAS directly and is the one exception to "all OpenBLAS calls live in `cobol/blas.cob`". The wrapper does not exist until M2, and this test checks the toolchain itself.

COBOL features this program uses, one sentence each:

- `COMP-1` declares a 4-byte native IEEE float, the same as a C `float`.
- `BINARY-LONG` is a native-endian 4-byte signed integer, the same as a C `int`. A plain `PIC 9 COMP` field is big-endian in GnuCOBOL and must not be passed to C.
- `05 TT-A-EL COMP-1 OCCURS 12 TIMES` under `01 TT-A` declares an array. Subscripts start at 1, and passing the group `TT-A` passes the address of the first element.
- `BY REFERENCE` passes the address of the item, which is what Fortran BLAS expects for every argument, including scalars.
- `RETURNING OMITTED` tells cobc to throw the C return value away. Without it, the value of a `void` function would be left in `RETURN-CODE`, the special register that `STOP RUN` uses as the exit status.
- `-fstatic-call` makes cobc emit a normal C call that the linker resolves against `-lopenblas`. Without it, libcob looks for a COBOL module called `sgemv_` at run time.
- `PIC -(6)9.9(6)` is an edited picture. Moving a number into it formats it for `DISPLAY`, here with a floating minus sign and six decimals.
- `MOVE 2.25 TO TT-EXP-EL(1)` sets float literals at run time, as the spike did. This avoids relying on `VALUE` clauses for `COMP-1` items.

### Checkpoint (`tools/checkpoint.py`) and Checkpoint_Lock

- `CHECKPOINT_DIR = models/Llama-3.2-1B-Instruct`.
- `CHECKPOINT_FILES = ("config.json", "generation_config.json", "model.safetensors", "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json")`, in this fixed order.
- `sha256_file(path)` reads in 8 MiB blocks.
- `load_lock()` loads and validates `checkpoint-lock.json`.
- `match_sources(hashes) -> list[str]` returns the repository ids whose lock entries match every present file.

`checkpoint-lock.json` lives at the repository root. It is outside `tools/` so its hex digests cannot trip the grep check of Requirement 6 criterion 7. The mirror entry is always there (Requirement 5 criterion 12). A lock created without gated access holds only the mirror:

```json
{
  "files": ["config.json", "generation_config.json", "model.safetensors",
            "tokenizer.json", "tokenizer_config.json", "special_tokens_map.json"],
  "sources": [
    {"repo_id": "unsloth/Llama-3.2-1B-Instruct", "role": "mirror",
     "revision": "<40 hex>", "sha256": {"config.json": "<64 hex>", "...": "..."}}
  ]
}
```

A lock created with an HF_Token that can read the gated repository has the primary entry first, then the mirror:

```json
  "sources": [
    {"repo_id": "meta-llama/Llama-3.2-1B-Instruct", "role": "primary",
     "revision": "<40 hex>", "sha256": {"...": "..."}},
    {"repo_id": "unsloth/Llama-3.2-1B-Instruct", "role": "mirror",
     "revision": "<40 hex>", "sha256": {"...": "..."}}
  ]
```

`load_lock()` requires exactly one `mirror` entry, at most one `primary` entry, primary before mirror, and the six file names in every entry. `primary_in_lock(lock) -> bool` reports whether the primary entry exists.

**How the real values are obtained.** `tools/lock_checkpoint.py` runs once in a task, with network access. The agent cannot read `models/` with file tools, but shell commands in tasks can hash it. The tool reads the HF_Token with `download.read_token`. It always locks the mirror. It locks the primary only when a token is present and `HfApi.model_info("meta-llama/Llama-3.2-1B-Instruct", token=…)` succeeds. Otherwise it prints `LOCK: primary not locked: <no HF token | access denied | token rejected>` and writes a mirror-only lock without stopping to ask. For each source it locks, the tool:

1. Lists the commits with `HfApi.list_repo_commits`, newest first.
2. For each commit, takes `lfs.sha256` from `HfApi.model_info(repo, revision=c, files_metadata=True)` for LFS files. For small non-LFS files it downloads them to a temporary directory at that commit and hashes them.
3. Picks the newest commit whose six hashes equal the local checkpoint's. If no commit matches, it falls back to the newest commit and reports that the local checkpoint does not match this source.

It writes the lock and prints `LOCK: local checkpoint matches <repo ids>`. If the local checkpoint matches no locked source, it prints `LOCK: local checkpoint matches no locked source` and exits 1, because `make download` would then refuse the present files. That case is reported to the user in the task result. The token value is passed only to `huggingface_hub` and never printed.

### Downloader (`tools/download.py`, Requirement 5)

```python
def read_token(env, repo_root) -> str | None   # HF_TOKEN env first, then .hf_token; blank counts as none
def plan(present: dict[str, str | None], lock) -> Plan   # pure; no I/O
def fetch_source(source, files, tmpdir, token, session) -> None   # raises SourceError(reason)
def redact(text: str, token: str | None) -> str
def main() -> int
```

`plan` considers only the sources present in the lock. It returns one of four results:

- `Skip`: every file is present and all of them match one source in the lock.
- `Refuse(lines)`: a present file matches no source in the lock, or the present files do not all match one single source in the lock.
- `Download(missing, sources_in_order, notes)`: the sources in the lock that match every present file, in lock order. With a primary entry and present files that match both sources (or no file present), that is the primary and then the mirror. If the present files match only one source, it is only that source (criterion 9).
  - When the lock has no primary entry, `sources_in_order` is the mirror alone and `notes` holds `not in checkpoint lock` (criterion 11).
- An error, if the lock itself is invalid.

`plan` looks at hashes only. Every present file is hashed before `plan` runs, so the skip and refuse cases make no network request (criteria 1 and 6).

The run, in order:

1. Delete leftover `models/.download-*/` directories from earlier runs.
2. Hash the present files and compute `plan`.
3. For `Download`, create `models/.download-<pid>/`. Set `HF_HOME` and `HF_HUB_CACHE` inside it, `HF_HUB_DISABLE_TELEMETRY=1` and `HF_HUB_ENABLE_HF_TRANSFER=0` before importing `huggingface_hub`, so the library writes nothing outside the temporary directory and picks up no cached token.
4. If `notes` holds `not in checkpoint lock`, print `DOWNLOAD: primary source unavailable: not in checkpoint lock`. No URL for the primary is built and no request goes to it.
5. For each source in `sources_in_order`:
   - If this is the primary and there is no token, record `no HF token` and move on to the next source.
   - Otherwise download every missing file into `tmp/<source-index>/`. Each file uses `hf_hub_url(repo, file, revision=lock_revision)`, `build_hf_headers(token=token or False)`, `get_session().get(url, stream=True, timeout=(10, 60), headers=…)` and `hf_raise_for_status`. It streams 8 MiB chunks while updating SHA-256, then compares the digest with the lock.
   - Classify errors as `GatedRepoError` (access denied), HTTP 401 (token rejected), `RepositoryNotFoundError`, `ReadTimeout` (`no data for 60 s`), `ConnectionError` and other `HfHubHTTPError` (with the status code).
   - For the primary, a failure prints `DOWNLOAD: primary source unavailable: <reason>` and moves on to the mirror (criterion 3).
   - A hash mismatch is not a source failure. It prints `DOWNLOAD: error: <file> expected <h> actual <h>` and stops without trying the other source (criterion 10).
6. When every missing file from one source has been downloaded and verified, `os.replace` each one into `models/Llama-3.2-1B-Instruct/` (same file system) and print `DOWNLOAD: done (source: <repo_id>)`.
7. In a `finally` block, delete the temporary directory. SIGINT and SIGTERM are turned into an exception by `tools.atomic.install_signal_cleanup`, so Ctrl-C also passes through `finally`.
8. When every source in `sources_in_order` has failed, print one line per tried source, `DOWNLOAD: error: <repo_id>: <reason>`, and exit 1. With both sources that is two lines (criterion 7). With a mirror-only lock, or a plan pinned to one source, it is one line (criteria 9 and 11).

**Token safety (criterion 8).** The token never appears in a format string. Every line printed, and every exception text, goes through `redact()`, which replaces the token value with `***`. The token reaches the library only through `build_hf_headers`. `HF_HOME` points into the temporary directory, which is deleted.

### Architecture_Constants (`tools/constants.py`, Requirement 6 criterion 7)

This is the only file under `tools/` that contains the numbers. Every other module imports from it.

```python
HIDDEN_SIZE = 2048; NUM_LAYERS = 16; NUM_HEADS = 32; NUM_KV_HEADS = 8; HEAD_DIM = 64
INTERMEDIATE_SIZE = 8192; VOCAB_SIZE = 128256; REGULAR_TOKENS = 128000
RMS_NORM_EPS = 1e-5; ROPE_THETA = 500000.0; ROPE_TYPE = "llama3"
ROPE_FACTOR = 32.0; ROPE_LOW_FREQ_FACTOR = 1.0; ROPE_HIGH_FREQ_FACTOR = 4.0
ROPE_ORIGINAL_MAX_POS = 8192; TIE_WORD_EMBEDDINGS = True; HIDDEN_ACT = "silu"
BOS_ID = 128000; EOS_ID = 128001; START_HEADER_ID = 128006; END_HEADER_ID = 128007; EOT_ID = 128009
SPECIAL_TEXTS = {128000: "<|begin_of_text|>", 128001: "<|end_of_text|>", 128006: "<|start_header_id|>",
                 128007: "<|end_header_id|>", 128009: "<|eot_id|>"}
CHECKS = (  # (constant name, config.json path, expected)
    ("HIDDEN_SIZE", "hidden_size", HIDDEN_SIZE), ...,
    ("ROPE_TYPE", "rope_scaling.rope_type", ROPE_TYPE), ...)
```

Integer codes that the binary files use (`HIDDEN_ACT_CODE_SILU = 1`, `ROPE_TYPE_CODE_LLAMA3 = 1`, `DTYPE_CODE_F32 = 1`) live in `weight_format.py`, because they belong to the format, not to the model.

`tools/tokenizer_cases.json` must not contain the strings `128256`, `500000` or `128006`. The convert and fixture tests import numbers from `constants.py`, so no other file under `tools/` needs them.

### Config_Checker (`tools/check_config.py`, Requirement 6)

```python
def matches(expected, actual) -> bool
def run_checks(config: dict | Exception, tokenizer: dict | Exception, generation_config: dict | Exception) -> list[CheckResult]
def main(argv) -> int
```

`matches` follows criterion 2:

- If `expected` is a `bool`, `actual` must be a `bool` with the same value.
- If `expected` is a number, `actual` must be an `int` or `float` and not a `bool`, and `actual == expected`. In Python, `500000 == 500000.0` and `1e-05 == 1e-5` are both true and exact.
- If `expected` is a `str`, `actual` must be a `str` and equal to it.

Each `CheckResult` prints as `<CONSTANT> <field> expected=<json> actual=<json|absent> ok|MISMATCH`.

Special token checks:

- `BOS_ID bos_token_id`.
- `EOT_ID config.json eos_token_id contains 128009 expected=128009 actual=<json> ok|MISMATCH`. A scalar `eos_token_id` is treated as a one-element list; the check passes if any element `matches` 128009. The mirror's `config.json` has `"eos_token_id": 128009`, so 128001 is not required here.
- `GENERATION_EOS_IDS generation_config.json eos_token_id expected=[128001, 128008, 128009] actual=<json> ok|MISMATCH`. The value must be a JSON list of the same length as `GENERATION_EOS_IDS`, and each element must `match` the expected id at the same position. A scalar, a reordered list, or a list with ids added or missing is a `MISMATCH`. Because `matches` compares numbers by value, `128001.0` counts as `128001`, as for every other number under criterion 2; `true` never counts as an id.
- One line per special id: `SPECIAL_<id> tokenizer.json added_tokens[<id>].content expected="<text>" actual=…`.

`constants.py` defines `EOM_ID = 128008` (`<|eom_id|>`) and `GENERATION_EOS_IDS = (EOS_ID, EOM_ID, EOT_ID)`, the stop ids that the Checkpoint's `generation_config.json` must list in this order.

A missing file or invalid JSON becomes one failure line, `CONFIG CHECK: FAILED`, followed by `<path>: <reason>`. Every check still runs and prints. The paths come from `--config` (`CONFIG=` in make), `--tokenizer` and `--generation-config`, which default to the Checkpoint files. `main` catches every exception and turns it into a failure line, so no traceback is printed.

### Atomic output (`tools/atomic.py`, Requirement 14)

```python
class Interrupted(BaseException): signum: int
def install_signal_cleanup() -> None      # SIGINT/SIGTERM -> raise Interrupted(signum)
def free_bytes(directory) -> int          # COBOTRON_FAKE_FREE_BYTES if set (must be a decimal int), else statvfs f_bavail*f_frsize
@contextmanager
def atomic_output(final_path) -> BinaryIO
```

`atomic_output`:

1. Removes stale `.<name>.tmp-*` files in the destination directory.
2. Opens `.<name>.tmp-<pid>` with `O_CREAT|O_EXCL|O_WRONLY`.
3. Yields the file.
4. On normal exit: `flush`, `os.fsync`, `os.replace(tmp, final)`, then `fsync` of the directory.
5. On any exception, including `Interrupted`: unlinks the temporary file and re-raises.

The entry points catch `Interrupted` and exit with status `128 + signum`. Callers do every validation before they enter `atomic_output`, so a rejected input never creates a temporary file (Requirement 8 criterion 5, Requirement 10 criterion 7, Requirement 11 criterion 10).

### Weight_File format and Weight_Reader (`tools/weight_format.py`)

```python
@dataclass(frozen=True)
class Field: name: str; offset: int; size: int; type: str; meaning: str   # type in TYPES
HEADER_FIELDS: tuple[Field, ...]; DIR_ENTRY_FIELDS: tuple[Field, ...]
HEADER_SIZE = 512; DIR_ENTRY_SIZE = 128; MAGIC = b"COBOTWGT"; FORMAT_VERSION = 1
def canonical_tensors() -> list[TensorSpec]   # (name, source_name, shape) x 146, from constants
def pack_header(values: dict) -> bytes; def unpack_header(b: bytes) -> dict
def pack_dir_entry(e: DirEntry) -> bytes; def unpack_dir_entry(b: bytes) -> DirEntry
def layout(specs: list[TensorSpec]) -> Layout   # offsets, DirEntry list, data_offset, file_size; used by converter and tests
CHECKSUM_FIELDS = (("header_checksum", 64, 8), ("payload_sha256", 208, 32))   # read as zero by header_checksum
def checksum(data: bytes) -> int                    # reference loop, the documented algorithm
def checksum_closed_form(data: bytes) -> int        # numpy, used as a model in tests
def header_checksum(header: bytes, directory: bytes) -> int   # zeroes CHECKSUM_FIELDS, then checksum()
PAYLOAD_CHUNK = 64 << 20
def hash_payload(buf, start: int, end: int, chunk: int = PAYLOAD_CHUNK) -> bytes   # hashlib over memoryview slices
CHECK_ORDER: tuple[str, ...]                        # 15 names, "payload_checksum" last
class WeightFormatError(Exception): check: str; detail: str
def open_weights(path, verify_payload: bool = True) -> WeightFile
    # .header, .entries, .tensor(name) -> read-only np.ndarray, .close()
```

`open_weights` maps the file read-only with `mmap.mmap(fd, 0, access=mmap.ACCESS_READ)` and runs `CHECK_ORDER` in order. Checks 1 to 14 read only the 19,200 header and directory bytes. Check 15, `payload_checksum`, hashes bytes [data_offset, file_size) with `hash_payload` and compares the digest with the stored `payload_sha256` field. Only after every check has passed does it build the views. Each view is `np.frombuffer(mm, dtype="<f4", count=n, offset=off).reshape(shape)`. A buffer from an `ACCESS_READ` mmap is read-only, so assigning to an element raises `ValueError` (Requirement 9 criterion 2). If a check fails, the mmap is closed and the error is raised before any header dict or view is returned (criterion 3).

**Payload verification option (Requirement 9 criteria 10 and 11).** `verify_payload=True` is the default. `verify_payload=False` skips check 15 and nothing else, so checks 1 to 14 still run in order. The full check takes about 3 to 5 s with the file in page cache and up to about 8 s cold (see Research findings). `hashlib` releases the GIL on large buffers, and the memoryview slices avoid copies, so peak memory does not grow.

| Caller | `verify_payload` | Why |
| --- | --- | --- |
| `tools.inspect_weights` | `False` | prints header and directory only |
| `test_weight_layout.py` | does not call `open_weights` | parses raw bytes itself and recomputes the Payload_Checksum independently with its own `hashlib` loop (Requirement 7 criterion 10) |
| `test_weight_content.py` | `True` (default) | the run that verifies the Payload_Checksum through the Weight_Reader in every `make test` (Requirement 9 criterion 11) |
| `test_weight_reader.py`, real-file round trip | `False` | header and directory values only; the payload is covered by the content test |
| `test_weight_reader.py`, synthetic files | `True` | the corruption catalogue needs check 15 (see Testing Strategy) |
| M3 numpy oracle | its choice | `True` once per session is about 5 s; `False` for repeated runs |

The M3 COBOL Weight_Loader never verifies the Payload_Checksum (Requirement 7 criterion 13). It verifies only the Header_Checksum, over 19,200 bytes, which is cheap even on the stock compiler.

### Weight_Converter (`tools/convert_weights.py`, Requirements 7, 8, 14)

1. `install_signal_cleanup()`.
2. Read the safetensors header: a u64 length and then JSON. Validate it against `canonical_tensors()`:
   - the name set, with extras such as `lm_head.weight` reported;
   - missing names;
   - every shape;
   - every dtype must be `BF16`;
   - the total element count must equal the sum of the canonical shapes.

   Collect every problem, print one line each (`WEIGHTS: error: <name> expected <shape/dtype> actual <…>`) and exit 1 before anything is created.
3. `source_sha = sha256_file(model.safetensors)`.
4. Compute the whole layout with `layout(canonical_tensors())`: offsets aligned to 64, the directory entries, `file_size`, and the header values (constants plus the floats parsed from `config.json`, which the Config_Checker has already confirmed). Compute the Header_Checksum with `header_checksum(header, directory)`. Both checksum fields are read as zero, so the Header_Checksum does not depend on the payload and is known before any tensor is written.
5. Check free space. If `free_bytes(models/cobotron) < file_size`, print `WEIGHTS: error: need <n> bytes, available <m> bytes` and exit 1 before creating the temporary file.
6. Inside `atomic_output(weights.bin)`, in this fill order:
   1. Write the header with the Header_Checksum filled in and `payload_sha256` as 32 zero bytes, then the directory, then zero padding up to `data_offset`.
   2. For each tensor in canonical order, take `np.memmap(model.safetensors, dtype="<u2", mode="r")` sliced to the tensor's range and convert it in chunks of 16 Mi elements: `(chunk.astype("<u4") << 16).tobytes()`, or `memoryview` of the result. Write each chunk, feed it to a running payload SHA-256, then write zero padding to the next multiple of 64 and feed the padding to the same hash. With the M1 shapes the padding is always empty, because every tensor size is a multiple of 64.
   3. `seek(208)` and write the 32-byte payload digest into `payload_sha256`. The Header_Checksum stays valid because it reads that field as zero.
   4. `flush`, then compute the SHA-256 of the whole temporary file for the summary line (Requirement 8 criterion 6) by reading it back through a read-only mmap in `PAYLOAD_CHUNK` slices. The file was just written, so this reads from page cache and takes about 3 s.
   5. Leave the context: `atomic_output` does `fsync`, rename and directory `fsync`.

   Every byte depends only on the Checkpoint and the converter source, so the output stays deterministic. An interruption at any of these steps leaves only the temporary file, which `atomic_output` deletes.
7. Print `WEIGHTS: tensors=146 elements=1235814400 bytes=<size> payload_sha256=<hex> sha256=<hex>`. The numbers are printed from variables, not literals. Exit 0.

Peak RSS is about one chunk in and one chunk out (64 MB each) plus page cache. The converter imports neither torch nor transformers.

### Weight_Inspector (`tools/inspect_weights.py`)

The inspector calls `open_weights(path, verify_payload=False)`, so it runs in well under a second. On `WeightFormatError` or a missing file it prints `INSPECT: error: <path>: <check or reason>` and exits 1.

Otherwise it prints one `name value` line per header field, in field order:

- integers in decimal;
- binary64 values with `repr(float)`, which in Python is the shortest string that reads back to the same double;
- `source_sha256` and `payload_sha256` as 64 lowercase hex digits each;
- `header_checksum` in decimal;
- `magic` as its ASCII text;
- reserved fields as `zero` or `NONZERO`.

Then it prints 146 lines of the form `<i> <name> [<d0>, <d1>] offset=<n> bytes=<n>`, ending with `145 norm [2048] …`.

### Tokenizer_File format and Tokenizer_Reader (`tools/tokenizer_format.py`)

```python
MAGIC = b"COBOTTOK"; FORMAT_VERSION = 1; HEADER_SIZE = 512
SECTIONS = ("id_table", "sorted_index", "byte_table", "merge_table", "special_table", "regex",
            "token_bytes", "class_letter", "class_number", "class_whitespace",
            "contraction_d", "contraction_e", "contraction_l", "contraction_m",
            "contraction_r", "contraction_s", "contraction_t", "contraction_v")
HEADER_FIELDS, ID_ENTRY_FIELDS, SORTED_ENTRY_FIELDS, BYTE_ENTRY_FIELDS, MERGE_ENTRY_FIELDS,
SPECIAL_ENTRY_FIELDS, CLASS_HEAD_FIELDS, CLASS_RANGE_FIELDS: tuple[Field, ...]
READER_CHECKS = ("magic", "format_version", "header_size", "file_size",
                 "section_bounds", "section_overlap", "entry_counts")
class TokenizerFormatError(Exception): check: str; section: str | None
def build(tokenizer_json: dict, class_sets: dict[str, list[int]]) -> bytes   # pure, deterministic
def open_tokenizer(path) -> TokenizerData   # all fields of Requirement 13 criterion 1
```

`Field` and the type names are shared with `weight_format.py`, through a small `tools/binfmt.py` that holds `Field`, `TYPES`, `pack_fields` and `unpack_fields`.

### Character class probes (`tools/classprobe.py`, Requirement 12)

The Pretokenizer_Regex uses `\p{L}`, `\p{N}`, `\s`, the literals `\r` (U+000D), `\n` (U+000A), space (U+0020) and apostrophe (U+0027), and the case-insensitive contraction group. The negated classes `[^\r\n\p{L}\p{N}]` and `[^\s\p{L}\p{N}]` are complements of unions of these. `\r` and `\n` are members of `\s`, and the regex mentions them as literals. **So the three Class_Tables plus four literal code points answer every construct, and no further tables are needed.** The COBOL pretokenizer in M4 compares the literals directly.

**Two ways of probing.** Both use the pinned `tokenizers` package.

- *Full pre-tokenizer*: `Tokenizer.from_file(tokenizer.json).pre_tokenizer.pre_tokenize_str(s)`. Each returned piece is a byte-level string. `byte_level.decode` maps it back to bytes, which are then decoded as UTF-8.
- *Single alternative*: `pre_tokenizers.Split(Regex(alt), behavior="removed", invert=False)`, where `alt` is one contraction alternative, written with the same `(?i:…)` flag, taken from the verified pattern. A probe that is entirely removed (`pre_tokenize_str(p) == []`) matched.

**Why single alternatives are needed.** For `'s`, `'t`, `'m` and `'d`, the full pre-tokenizer returns the same pieces whichever of the four letters matched: `'` followed by c gives the piece `'c`. Pre-tokenizing with the loaded pre-tokenizer can therefore observe only the union of these four sets, not each letter's set. The same applies to r and v, which both appear in the shape `'?e`. Single-alternative patterns run in the same regex engine with the same flags, and they attribute each match to one letter. The full pre-tokenizer then cross-checks the union and the multi-letter positions. This is what Requirement 12 criterion 4 asks for: each Contraction_Letter_Set equals the matches of its single contraction alternative in the pinned `tokenizers` regex engine, and the unions agree with the loaded pre-tokenizer.

Probe strings for a code point c, with membership as defined:

| Table | Probe | Engine | c is a member iff |
| --- | --- | --- | --- |
| letter `\p{L}` | `"a" + c` | full | the first piece is `"a" + c` |
| number `\p{N}` | `"1" + c` | full | the first piece is `"1" + c` |
| whitespace `\s` | `"\t\t" + c` | full | the only piece is `"\t\t" + c` |
| s, t, m, d | `"'" + c` | `(?i:'s)`, `(?i:'t)`, `(?i:'m)`, `(?i:'d)` | everything removed |
| r / v | `"'" + c + "e"` | `(?i:'re)` / `(?i:'ve)` | everything removed |
| e | `"'r" + c` and `"'v" + c` | `(?i:'re)`, `(?i:'ve)` | both removed (they must agree, or the converter fails) |
| l | `"'" + c + "l"` and `"'l" + c` | `(?i:'ll)` | both removed (must agree) |

Why the full probes work:

- `"a" + c`: the letter alternative `[^\r\n\p{L}\p{N}]?\p{L}+` matches at position 0 and extends over c only when c is a letter. No earlier alternative can match at `a`.
- `"1" + c`: `\p{N}{1,3}` takes c only when c is a number. The letter alternative cannot start at a digit.
- `"\t\t" + c`: a single piece containing both tabs and c can only come from `\s+(?!\S)` or `\s*[\r\n]+`. Both require c to be whitespace. The ` ?[^\s…]` alternative allows only a leading space, not a tab, and the letter alternative allows at most one prefix character.

Cross-check probes against the full pre-tokenizer (used by the class agreement test, not by the converter):

| Observable set | Probes | c is a member iff the pieces are |
| --- | --- | --- |
| s ∪ t ∪ m ∪ d | `"'" + c + "a"` and `"'" + c + "\n"` | `["'"+c, "a"]` and `["'"+c, "\n"]` |
| r ∪ v | `"'" + c + "ea"` | `["'"+c+"e", "a"]` |
| e (after r) | `"'r" + c + "a"` | `["'r"+c, "a"]` |
| e (after v) | `"'v" + c + "a"` | `["'v"+c, "a"]` |
| l (first) | `"'" + c + "la"` | `["'"+c+"l", "a"]` |
| l (second) | `"'l" + c + "a"` | `["'l"+c, "a"]` |

The single-letter row needs both probes. A punctuation c gives `'c` and `a` in the first probe, but `'c\n` as one piece in the second, because ` ?[^\s\p{L}\p{N}]+[\r\n]*` takes the newline. A letter outside the sets gives `'ca` in the first probe. `'re` and `'ve` share the shape `'?e`, so the full pre-tokenizer sees only r ∪ v there. Each row's observed set must equal the set predicted from the eight per-letter tables (a union where the row says so).

```python
PROBES: dict[str, ProbeSpec]                  # the table above, documented in docs/tokenizer-format.md
def measure(tokenizer_json, workers=None) -> dict[str, list[int]]          # 11 sorted code point lists
def cross_check(tokenizer_json, tables, workers=None) -> list[Disagreement]
def to_ranges(cps: list[int]) -> list[tuple[int, int]]
SCALARS = chain(range(0, 0xD800), range(0xE000, 0x110000))   # 1,112,064 values
```

`measure` splits `SCALARS` into chunks of 65,536 code points and maps them over a `ProcessPoolExecutor(max_workers=min(os.cpu_count(), 16))`. The initializer loads the tokenizer once per worker. Results are put back in chunk order, so the output is deterministic. About 12 million `pre_tokenize_str` calls take roughly 5 to 10 seconds on 12 cores.

### Tokenizer_Converter (`tools/convert_tokenizer.py`, Requirements 10, 11, 12)

1. `install_signal_cleanup()`. Load `tokenizer.json`.
2. Validate everything before writing anything, collecting all errors:
   - Configuration (Requirement 11 criterion 7): normalizer `null`; pre-tokenizer `Sequence` of exactly `Split{pattern.Regex == EXPECTED_PATTERN, behavior "Isolated", invert false}` and `ByteLevel{add_prefix_space false, use_regex false}`; decoder type `ByteLevel`; model `BPE` with `ignore_merges true`, `byte_fallback false`, and `dropout`, `unk_token`, `continuing_subword_prefix` and `end_of_word_suffix` all null or absent. Each difference prints `TOKENIZER: error: <setting> expected <v> actual <v>`.
   - Vocabulary (Requirement 10 criterion 7): ids exactly 0 to 127999; every character in the GPT-2 table; non-empty bytes; no duplicate bytes; a single-byte token for each of the 256 byte values.
   - Added tokens (Requirement 11 criterion 9): ids exactly 128000 to 128255; `special` true; `lstrip`, `rstrip`, `single_word` and `normalized` false; no text equal to a Regular_Token string.
   - Merges (Requirement 11 criterion 8): each merge is either `"a b"` (split on the one space; byte-level token strings never contain U+0020) or `[a, b]`; both parts and their concatenation are Regular_Tokens; no repeated (left, right) pair. Each problem prints the zero-based position and the text.
3. `class_sets = classprobe.measure(tokenizer.json)`, failing if the two measurements of `e` or of `l` disagree.
4. `blob = tokenizer_format.build(tokenizer_json, class_sets)`, then write it through `atomic_output(tokenizer.bin)`.
5. Print `TOKENIZER: regular=128000 special=256 sorted=128000 max_token_bytes=<n> merges=<m> regex_bytes=<r> bytes=<size> sha256=<hex>`, with every number taken from the data, and exit 0.

`EXPECTED_PATTERN` is defined once in `tokenizer_format.py` and documented in `docs/tokenizer-format.md`:

```text
(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}{1,3}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+
```

### Tokenizer_Inspector (`tools/inspect_tokenizer.py`)

The inspector calls `open_tokenizer`. On an error it prints `INSPECT: error: <path>: <check> (<section>)` and exits 1.

Otherwise it prints:

- every header field as `name value`;
- `section <name> entries=<n> offset=<o> length=<l>` for each section;
- `sorted[<k>] id=<id> bytes=<hex>` for k = 0 to 4;
- `class <name> ranges=<n>` for the three Class_Tables;
- `contraction <letter> code_points=<n>` for the eight Contraction_Letter_Sets.

It exits 0.

### Fixture_Generator (`tools/make_fixtures.py`, Requirements 16, 17)

```python
PROMPT = "What is the capital of Poland?"; DATE_STRING = "26 Jul 2024"
TORCH_THREADS = 4; MAX_NEW_TOKENS = 128; ATTN = "eager"
def acceptance(checkpoint) -> dict
def tokenizer_cases(checkpoint, cases_path) -> dict
def serialize(obj) -> bytes   # json.dumps(obj, sort_keys=True, indent=2, ensure_ascii=False).encode() + b"\n"
def write_fixture(path, content: bytes, label) -> None   # refuse-on-difference, else temp + rename
def main(argv) -> int   # --out-dir (default tests/fixtures), --only acceptance|tokenizer
```

**Acceptance fixture**, in order. Every refusal exits 1 without writing.

1. Lock check (Requirement 16 criterion 9): hash `model.safetensors`, `tokenizer.json` and `tokenizer_config.json`. Each file must equal that file's entry for at least one lock source. Print every mismatch, then exit, before importing torch.
2. `torch.set_num_threads(TORCH_THREADS)`, `torch.set_num_interop_threads(1)`, `torch.use_deterministic_algorithms(True)`.
3. `tok = AutoTokenizer.from_pretrained(checkpoint)`. If `tok.chat_template` is empty, refuse with `no chat template`.
4. Render with `text = tok.apply_chat_template([{"role": "user", "content": PROMPT}], tokenize=False, add_generation_prompt=True, date_string=DATE_STRING)`, and get `ids` from the same call with `tokenize=True`.
5. Checks, in order, printing the failing check's name:
   - `ids == tok(text, add_special_tokens=False).input_ids`;
   - `ids[0] == BOS_ID` and BOS occurs once;
   - `text` ends with `<|start_header_id|>assistant<|end_header_id|>\n\n` and not with three newlines;
   - `text` contains the line `Today Date: 26 Jul 2024`.
6. `model = AutoModelForCausalLM.from_pretrained(checkpoint, torch_dtype=torch.float32, attn_implementation="eager").eval()`. If any parameter's dtype is not `float32`, print the parameter's name and refuse.
7. Greedy loop under `torch.inference_mode()`:
   - `out = model(input_ids=ids_tensor, use_cache=True)`.
   - Each step: `logits = out.logits[0, -1]`, `m = logits.max()`, `next = int((logits == m).nonzero()[0])`, which picks the lowest id on ties. Append it. Stop if `next in eos_ids`, where `eos_ids` is `generation_config.json`'s `eos_token_id` as a list. The stop set for generation, here and in the COBOL generation loop in M6, comes from `generation_config.json` `eos_token_id`, not from `config.json`, because the mirror's `config.json` lists only 128009. Otherwise run `out = model(input_ids=[[next]], past_key_values=out.past_key_values, use_cache=True)`.
   - After 128 new ids without a stop id, print the decoded text and refuse.
8. Self-check: `model.generate(ids_tensor, GenerationConfig(do_sample=False, max_new_tokens=128, eos_token_id=eos_ids, pad_token_id=EOS_ID))` must give the same ids. This catches a bug in the hand-written loop. A difference is printed and refused.
9. `answer_ids` are the generated ids without the stop id. `answer_text = tokenizers.Tokenizer.from_file(tokenizer.json).decode(answer_ids, skip_special_tokens=False)`.
10. Build the fixture dict (schema in Data Models) and call `write_fixture`. Print `FIXTURES: acceptance.json (<n> prompt ids, <m> answer ids)`.

**Tokenizer fixture.**

1. Load `tools/tokenizer_cases.json` and validate it (Requirement 17 criteria 1 and 8): 20 to 40 cases; non-empty; at most 1024 UTF-8 bytes; unique; every category from the fixed set of eight with at least two cases; the per-category content rules (Polish letters, U+200D, U+0009, U+000D U+000A, four consecutive ASCII digits, a contraction, a Special_Token text). Print every broken rule.
2. For each case, in file order:
   - `text_hex`.
   - Pretokens: split the text at Special_Token occurrences, scanning left to right and taking the longest Special_Token text that matches at each position. Each occurrence is one pretoken. Each segment in between goes through the full pre-tokenizer, and each piece is mapped back to bytes with `byte_level.decode`.
   - `ids = Tokenizer.encode(text, add_special_tokens=False).ids`.
   - `decoded = Tokenizer.decode(ids, skip_special_tokens=False)`.
   - For cases without Special_Token text, `decoded` must equal the text, byte for byte. Otherwise print the case index and both hex strings and refuse (criterion 3).
3. `write_fixture`, then print `FIXTURES: tokenizer-cases.json (<k> cases)`.

**`write_fixture`** (Requirement 16 criterion 10, applied to both fixtures). If the file exists and its parsed JSON differs from the new content, print `FIXTURES: error: <file> differs in: <comma-separated field paths>` and exit 1 without touching it. Field paths are top-level keys for the acceptance fixture and `cases[<i>].<key>` for the tokenizer fixture. Otherwise write through `atomic_output` and rename, even when the content is identical. To regenerate on purpose, delete the file first. Applying the same rule to the tokenizer fixture keeps a change to `tokenizer_cases.json` from silently rewriting a committed reference.

### Conversion orchestration (`scripts/convert.sh`, Requirement 14)

```text
1. For each Checkpoint file: if missing, print "CONVERT: missing <file>" and remember it.
   If any was missing, print "CONVERT: run 'make download' first" and exit 1.
2. check-config     -> on failure: "CONVERT: step check-config failed", exit 1
3. convert-weights  -> on failure: "CONVERT: step convert-weights failed", exit 1
4. convert-tokenizer-> on failure: "CONVERT: step convert-tokenizer failed", exit 1
5. sha256sum both outputs: "models/cobotron/weights.bin <hex>", "models/cobotron/tokenizer.bin <hex>"
6. "CONVERT: done"
```

`mkdir -p models/cobotron` comes before step 3. Steps never run in parallel.

### Test runner (`scripts/run-tests.sh`, Requirement 18)

1. **Preconditions** (criterion 5). Each item that fails prints `TEST: missing <item>: run 'make <target>'`:
   - every Checkpoint file → `download`;
   - `.venv/` → `venv`, and `make -s venv-check` passing → `venv`;
   - `models/cobotron/weights.bin` and `tokenizer.bin` → `convert`;
   - `tests/fixtures/acceptance.json` → `fixtures`.

   If anything failed, exit 1 before running any test.
2. **Test table.** Entries are `name|command|expected final line`, in the order of criterion 2:

   ```text
   toolchain|make -s --no-print-directory toolchain-check|TOOLCHAIN TESTS: all passed
   lint|make -s --no-print-directory lint|LINT: ok
   repo-hygiene|tests/integration/repo-hygiene.sh|REPO-HYGIENE TESTS: all passed
   config-check|$PY tests/python/test_config_check.py|CONFIG-CHECK TESTS: all passed
   weight-layout|$PY tests/python/test_weight_layout.py|WEIGHT-LAYOUT TESTS: all passed
   weight-content|$PY tests/python/test_weight_content.py|WEIGHT-CONTENT TESTS: all passed
   weight-reader|$PY tests/python/test_weight_reader.py|WEIGHT-READER TESTS: all passed
   tokenizer-vocab|$PY tests/python/test_tokenizer_vocab.py|TOKENIZER-VOCAB TESTS: all passed
   tokenizer-merges|$PY tests/python/test_tokenizer_merges.py|TOKENIZER-MERGES TESTS: all passed
   class-tables|$PY tests/python/test_class_tables.py|CLASS-TABLES TESTS: all passed
   tokenizer-reader|$PY tests/python/test_tokenizer_reader.py|TOKENIZER-READER TESTS: all passed
   format-docs|$PY tests/python/test_format_docs.py|FORMAT-DOCS TESTS: all passed
   tokenizer-fixture|$PY tests/python/test_tokenizer_fixture.py|TOKENIZER-FIXTURE TESTS: all passed
   acceptance-fixture|$PY tests/python/test_acceptance_fixture.py|ACCEPTANCE-FIXTURE TESTS: all passed
   convert-determinism|tests/integration/convert-determinism.sh|CONVERT-DETERMINISM TESTS: all passed
   convert-interrupt|tests/integration/convert-interrupt.sh|CONVERT-INTERRUPT TESTS: all passed
   ```
3. **Each test** runs with stdout and stderr merged into `build/test-logs/<name>.log`, which is also streamed to the terminal. A test passes only if:
   - its exit status is 0;
   - its last non-empty line equals the expected line exactly;
   - no line starts with `SKIP` (criterion 3: a skipped check counts as a failure).

   The runner prints `<name>: passed` or `<name>: FAILED`. It always goes on to the next test.
4. **End.** Run `git status --porcelain tests/fixtures/`. Non-empty output adds the failure `fixtures-unchanged` (criterion 6). Print `M1 TESTS: all passed` and exit 0, or `M1 TESTS: FAILED: <names>` and exit 1.

`tests/python/harness.py` gives the Python drivers a common shape:

```python
class Run:
    def check(self, cond: bool, msg: str) -> bool    # records failure and prints msg; never raises
    def finish(self, name: str) -> NoReturn          # prints "<NAME> TESTS: all passed" + exit 0, or the failure count + exit 1
def driver_name(path) -> str                         # test_weight_layout.py -> WEIGHT-LAYOUT (criterion 4)
```

## Data Models

### Type legend (shared by both formats; appears in both Format_Docs)

| Type | Bytes | Signedness | Endianness | GnuCOBOL USAGE (tech.md mapping) |
| --- | --- | --- | --- | --- |
| `bytes[n]` | n | n/a | n/a | `PIC X(n)` |
| `i32` | 4 | signed two's complement, values 0 to 2,147,483,647 in these files | LE | `BINARY-LONG` |
| `u32` | 4 | unsigned, values below 2^31 in these files | LE | `BINARY-LONG` (safe because every value is below 2^31) |
| `u64` | 8 | unsigned | LE | `BINARY-DOUBLE UNSIGNED` |
| `f64` | 8 | IEEE 754 binary64 | LE | `COMP-2` |
| `f32` | 4 | IEEE 754 binary32 (tensor data only) | LE | `COMP-1` |

`tech.md` has no mapping for an unsigned 32-bit integer. Every `u32` value in the Tokenizer_File (ids, ranks, counts, code points, flags) is below 2^31, so `BINARY-LONG` reads it correctly.

### Weight_Header (512 bytes)

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 8 | bytes[8] | n/a | magic | ASCII `COBOTWGT` |
| 8 | 4 | i32 | LE | format_version | 1 |
| 12 | 4 | i32 | LE | dtype_code | 1 = float32 (the only code) |
| 16 | 8 | u64 | LE | header_size | 512 |
| 24 | 8 | u64 | LE | dir_offset | 512 (equals header_size) |
| 32 | 8 | u64 | LE | dir_entry_size | 128 |
| 40 | 8 | u64 | LE | tensor_count | 146 |
| 48 | 8 | u64 | LE | data_offset | 19200 = 512 + 146 × 128, a multiple of 64 |
| 56 | 8 | u64 | LE | file_size | 4,943,276,800 for M1 |
| 64 | 8 | u64 | LE | header_checksum | Header_Checksum, see "Header_Checksum" |
| 72 | 4 | i32 | LE | tied_embeddings | 1 = output projection reuses `tok_embeddings` |
| 76 | 4 | i32 | LE | hidden_size | 2048 |
| 80 | 4 | i32 | LE | num_layers | 16 |
| 84 | 4 | i32 | LE | num_heads | 32 |
| 88 | 4 | i32 | LE | num_kv_heads | 8 |
| 92 | 4 | i32 | LE | head_dim | 64 |
| 96 | 4 | i32 | LE | intermediate_size | 8192 |
| 100 | 4 | i32 | LE | vocab_size | 128256 |
| 104 | 4 | i32 | LE | hidden_act_code | 1 = silu |
| 108 | 4 | i32 | LE | rope_type_code | 1 = llama3 |
| 112 | 4 | i32 | LE | rope_original_max_pos | 8192 |
| 116 | 4 | i32 | LE | bos_id | 128000 |
| 120 | 4 | i32 | LE | eos_id | 128001 |
| 124 | 4 | i32 | LE | start_header_id | 128006 |
| 128 | 4 | i32 | LE | end_header_id | 128007 |
| 132 | 4 | i32 | LE | eot_id | 128009 |
| 136 | 8 | f64 | LE | rms_norm_eps | `config.json` `rms_norm_eps` |
| 144 | 8 | f64 | LE | rope_theta | `config.json` `rope_theta` |
| 152 | 8 | f64 | LE | rope_factor | `rope_scaling.factor` |
| 160 | 8 | f64 | LE | rope_low_freq_factor | `rope_scaling.low_freq_factor` |
| 168 | 8 | f64 | LE | rope_high_freq_factor | `rope_scaling.high_freq_factor` |
| 176 | 32 | bytes[32] | n/a | source_sha256 | raw SHA-256 of `model.safetensors` |
| 208 | 32 | bytes[32] | n/a | payload_sha256 | Payload_Checksum: raw SHA-256 of bytes [data_offset, file_size), padding included |
| 240 | 272 | bytes[272] | n/a | reserved | zero |

Every field starts at a multiple of its own size; `payload_sha256` is a byte array, so it needs no alignment, and it starts on a 16-byte boundary anyway. The new field takes 32 of the 304 reserved bytes, so the header stays 512 bytes, `data_offset` stays 19,200 and the file size is unchanged. Code 0 is invalid for every code field, so a zeroed header fails.

### Tensor_Directory entry (128 bytes)

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 64 | bytes[64] | n/a | name | printable ASCII 0x21 to 0x7E, NUL padded, at least one NUL |
| 64 | 4 | i32 | LE | ndim | 1 or 2 |
| 68 | 4 | bytes[4] | n/a | reserved0 | zero |
| 72 | 8 | u64 | LE | dim0 | rows (Hugging Face shape[0]) |
| 80 | 8 | u64 | LE | dim1 | columns, or 0 when ndim is 1 |
| 88 | 8 | u64 | LE | dim2 | 0 |
| 96 | 8 | u64 | LE | dim3 | 0 |
| 104 | 8 | u64 | LE | data_offset | from the start of the file, a multiple of 64 |
| 112 | 8 | u64 | LE | byte_length | 4 × product of the used dims |
| 120 | 8 | bytes[8] | n/a | reserved1 | zero |

Canonical_Order and shapes, all derived from `constants.py`:

| Index | Name | Shape | Source |
| --- | --- | --- | --- |
| 0 | `tok_embeddings` | [128256, 2048] | `model.embed_tokens.weight` |
| 1 + 9i | `layer.<i>.attn_norm` | [2048] | `model.layers.<i>.input_layernorm.weight` |
| 2 + 9i | `layer.<i>.wq` | [2048, 2048] | `…self_attn.q_proj.weight` |
| 3 + 9i | `layer.<i>.wk` | [512, 2048] | `…self_attn.k_proj.weight` |
| 4 + 9i | `layer.<i>.wv` | [512, 2048] | `…self_attn.v_proj.weight` |
| 5 + 9i | `layer.<i>.wo` | [2048, 2048] | `…self_attn.o_proj.weight` |
| 6 + 9i | `layer.<i>.ffn_norm` | [2048] | `…post_attention_layernorm.weight` |
| 7 + 9i | `layer.<i>.w1` | [8192, 2048] | `…mlp.gate_proj.weight` |
| 8 + 9i | `layer.<i>.w3` | [8192, 2048] | `…mlp.up_proj.weight` |
| 9 + 9i | `layer.<i>.w2` | [2048, 8192] | `…mlp.down_proj.weight` |
| 145 | `norm` | [2048] | `model.norm.weight` |

Every tensor size is a multiple of 64 bytes, so the tensors are contiguous from `data_offset` 19,200 on. 1,235,814,400 elements × 4 bytes = 4,943,257,600 data bytes, and 19,200 + 4,943,257,600 = 4,943,276,800 bytes in total. The rows of wq and wk are stored as Hugging Face holds them. RoPE therefore pairs element j with element j + 32 inside each 64-element head (the `rotate_half` convention). `docs/weight-format.md` states this for M5.

### Header_Checksum

The Header_Checksum is computed over the 512 header bytes, with both checksum fields read as zero (bytes 64 to 71, the Header_Checksum itself, and bytes 208 to 239, the Payload_Checksum), followed by the 18,688 directory bytes: 19,200 bytes in all. The M3 COBOL Weight_Loader verifies this checksum, and only this one, at every start. Its input is about 19 KB, so the byte loop is cheap even on the stock compiler.

```text
P = 2147483647                     (2^31 - 1, prime)
A = 1, B = 0
for each byte b (0..255) in order:
    A = A + b;  if A >= P then A = A - P
    B = B + A;  if B >= P then B = B - P
checksum = B * 2^32 + A            (stored u64: low 4 bytes = A, high 4 bytes = B)
```

Why this algorithm:

- **It needs no arithmetic beyond 2^32.** A and B stay below 2^31, `A + b` and `B + A` stay below 2^32, and the packed value is below 2^63. A COBOL `BINARY-DOUBLE` holds every intermediate value, so whether GnuCOBOL computes natively or in its decimal intermediate form makes no difference, and `ON SIZE ERROR` can never trigger.
- **COBOL never has to form the 64-bit value.** In M3, the COBOL loader puts a `REDEFINES` over the checksum field as two `BINARY-LONG` items (low half first, because the file is little-endian) and compares them with A and B. A `REDEFINES` gives a second description of the same bytes. The loop reads each byte as `FUNCTION ORD(byte) - 1`; `ORD` returns the 1-based position in the character set, so subtracting 1 gives the byte value.
- **It catches every single-byte change.** Changing one byte by d, with 0 < |d| ≤ 255 < P, changes A by d mod P, which is not 0 (Requirement 7 criterion 5). Bytes inside the two checksum fields are read as zero, so they are outside the covered range by definition.
- **It does not cover the payload.** Covering 4.9 GB with a COBOL byte loop would take over an hour on the stock compiler. The payload has its own SHA-256 (see "Payload_Checksum"), which only Python checks.
- **Rejected alternative: FNV-1a 64.** It needs XOR, which standard COBOL lacks (it would need `CBL_XOR`), and a 64-bit multiply that wraps modulo 2^64. Whether GnuCOBOL truncates or traps on that overflow depends on the compiler options. Both are risks this algorithm avoids. Adler-style sums detect fewer multi-byte errors, which is acceptable here: the checksum guards against truncated or stray-edited headers, not against attacks.

Worked examples, computed with the reference loop and repeated in `docs/weight-format.md`. The first two exercise the loop on its own. The third is a full 19,200-byte covered range and shows the zeroing of both checksum fields:

| Input | A | B | Header_Checksum (decimal) | Header_Checksum (hex) | stored bytes (LE) |
| --- | --- | --- | --- | --- | --- |
| `61 62 63` ("abc") | 295 | 589 | 2529735737639 | 0x0000024D00000127 | `27 01 00 00 4d 02 00 00` |
| 4200 × `ff` | 1071001 | 102156053 | 438756906724513689 | 0x0616C71500105799 | `99 57 10 00 15 c7 16 06` |
| 19,200 bytes, byte i = i mod 256, with bytes 64 to 71 and 208 to 239 read as zero | 2440309 | 1776302022 | 7629159092311112821 | 0x69E037C600253C75 | `75 3c 25 00 c6 37 e0 69` |

The second example is large enough that B wraps past P. In the third, the bytes at 64 to 71 and 208 to 239 give the same result whatever they hold, which is what lets the converter write the Payload_Checksum after the Header_Checksum. `header_checksum` applied to the third input with any content in those two fields returns the value in the table, and the documentation consistency test recomputes all three rows.

### Payload_Checksum

The Payload_Checksum is the SHA-256 of the Weight_File bytes from `data_offset` (19,200) up to `file_size`, padding included: 4,943,257,600 bytes for M1. It is stored as 32 raw bytes in `payload_sha256`, so `tail -c +19201 weights.bin | sha256sum` prints the same digest in hex (Requirement 7 criterion 12). The Weight_Reader checks it by default, last in its check order. The M3 Weight_Loader never checks it.

`docs/weight-format.md` gets a "Checksums" section that states both definitions, the three worked Header_Checksum examples, the `sha256sum` command above, and that the Weight_Loader checks only the Header_Checksum at start-up (Requirement 15 criterion 2). Its Weight_Header table has the `payload_sha256` row, and its check order list has the 15 names of `CHECK_ORDER`. The documentation consistency test compares all three with the code (Property 22).

### Weight_Reader check order (`CHECK_ORDER`, Requirement 9 criteria 3, 8 and 9)

Each check assumes that all earlier checks passed. Errors read `WeightFormatError(check, detail)`, for example `header_checksum: stored 0x… computed 0x…` or `payload_checksum: stored <hex> computed <hex>`.

| # | Check name | Fails when |
| --- | --- | --- |
| 1 | `magic` | file shorter than 8 bytes, or bytes 0 to 7 are not `COBOTWGT` |
| 2 | `format_version` | not 1 |
| 3 | `header_size` | not 512, or the file is shorter than 512 bytes |
| 4 | `dtype` | `dtype_code` is not 1 (float32) |
| 5 | `tensor_count` | not 146 |
| 6 | `directory_layout` | `dir_offset` is not `header_size`, `dir_entry_size` is not 128, or `data_offset` is not a multiple of 64 or is below the end of the directory |
| 7 | `file_size` | the `file_size` field is not the size from `os.fstat`, or the file ends before the directory does |
| 8 | `header_checksum` | the recomputed Header_Checksum is not the stored one |
| 9 | `architecture` | any stored constant or code is not the `constants.py` value (f64 compared bit for bit) |
| 10 | `canonical_order` | an entry's name, ndim, dims (unused dims must be 0) or name padding is not the Canonical_Order entry |
| 11 | `alignment` | a tensor `data_offset` is not a multiple of 64 |
| 12 | `byte_length` | `byte_length` is not 4 × product of the dims |
| 13 | `overlap` | offsets do not increase strictly, a tensor starts before the end of the previous one, or the first tensor starts before `data_offset` |
| 14 | `bounds` | a tensor ends past `file_size`, or the last tensor's end is not `file_size` |
| 15 | `payload_checksum` | SHA-256 of bytes [data_offset, file_size) is not `payload_sha256`; skipped only with `verify_payload=False` |

Check 8 is the Header_Checksum. Checks 5 and 6 come before it because they decide which bytes it covers. The `file_size` check comes before it because it guarantees that the directory lies inside the file. The `payload_checksum` check is last because it is the only one that reads the 4.9 GB payload, so every cheaper check has already passed (Requirement 9 criterion 8). `docs/weight-format.md` lists these 15 names one per line, in this order.

### Tokenizer_File header (512 bytes)

| Offset | Size | Type | Endianness | Name | Meaning |
| --- | --- | --- | --- | --- | --- |
| 0 | 8 | bytes[8] | n/a | magic | ASCII `COBOTTOK` |
| 8 | 4 | u32 | LE | format_version | 1 |
| 12 | 4 | u32 | LE | section_count | 18 |
| 16 | 8 | u64 | LE | header_size | 512 |
| 24 | 8 | u64 | LE | file_size | total bytes |
| 32 | 8 | u64 | LE | max_token_bytes | longest Token_Bytes over all 128,256 ids |
| 40 | 4 | u32 | LE | token_count | 128256 |
| 44 | 4 | u32 | LE | regular_count | 128000 |
| 48 | 4 | u32 | LE | special_count | 256 |
| 52 | 4 | u32 | LE | merge_count | number of merges |
| 56 | 4 | u32 | LE | ignore_merges | 1 if `model.ignore_merges` is true, else 0 |
| 60 | 4 | u32 | LE | bos_id | 128000 |
| 64 | 4 | u32 | LE | eos_id | 128001 |
| 68 | 4 | u32 | LE | start_header_id | 128006 |
| 72 | 4 | u32 | LE | end_header_id | 128007 |
| 76 | 4 | u32 | LE | eot_id | 128009 |
| 80 + 16k | 8 | u64 | LE | `<section k>_offset` | from the start of the file, a multiple of 64 |
| 88 + 16k | 8 | u64 | LE | `<section k>_length` | bytes |
| 368 | 144 | bytes[144] | n/a | reserved | zero |

k runs from 0 to 17 over `SECTIONS`, in order: `id_table`, `sorted_index`, `byte_table`, `merge_table`, `special_table`, `regex`, `token_bytes`, `class_letter`, `class_number`, `class_whitespace`, `contraction_d`, `contraction_e`, `contraction_l`, `contraction_m`, `contraction_r`, `contraction_s`, `contraction_t`, `contraction_v`. The Format_Docs table lists all 36 section fields as their own rows (for example `id_table_offset` at 80 and `id_table_length` at 88), so that the documentation consistency test can compare each one.

Sections are written in `SECTIONS` order, each starting at the next multiple of 64, with zero bytes in between.

### Tokenizer_File section entries

| Section | Entry structure | Entry size | Entries | Content |
| --- | --- | --- | --- | --- |
| `id_table` | Id table entry | 16 | 128,256, in id order | `offset u64` (into `token_bytes`, from the start of the file), `length u64` (≥ 1) |
| `sorted_index` | Sorted index entry | 4 | 128,000 | `id u32`, ordered by Token_Bytes under unsigned byte-wise comparison; a proper prefix sorts first |
| `byte_table` | Byte table entry | 4 | 256 | `id u32`; entry b is the Regular_Token whose bytes are the single byte b |
| `merge_table` | Merge table entry | 16 | merge_count | `left u32`, `right u32`, `rank u32`, `result u32`; sorted by (left, right) |
| `special_table` | Special token entry | 24 | 256, ids 128000 to 128255 in order | `id u32`, `reserved u32` (zero), `offset u64`, `length u64` (the text inside `token_bytes`) |
| `regex` | none (raw bytes) | n/a | n/a | UTF-8 pattern, no terminator; its length is `regex_length` |
| `token_bytes` | none (raw bytes) | n/a | n/a | the Token_Bytes of ids 0 to 128255 back to back, no separators; Special_Tokens as the UTF-8 of their text |
| `class_*`, `contraction_*` | Class table head, then Class ranges | 8 + 8n | n ranges | head: `range_count u32`, `reserved u32`; range: `start u32`, `end u32` (inclusive) |

Each entry structure gets its own six-column table in `docs/tokenizer-format.md`: Id table entry, Sorted index entry, Byte table entry, Merge table entry, Special token entry, Class table head and Class range.

How M4 will use these sections:

- Byte-to-id lookup is a binary search of `sorted_index`, comparing against `token_bytes` through `id_table`.
- BPE looks up a pair with a binary search of `merge_table` on (left, right) and takes the lowest rank among the candidate pairs.
- With `ignore_merges` set, a pretoken whose bytes are a Regular_Token is emitted directly, without BPE.

### Tokenizer_Reader checks (Requirement 13 criterion 2)

| # | Check | Fails when | Section reported |
| --- | --- | --- | --- |
| 1 | `magic` | not `COBOTTOK`, or the file is shorter than 8 bytes | none |
| 2 | `format_version` | not 1 | none |
| 3 | `header_size` | not 512, or the file is shorter than 512 bytes | none |
| 4 | `file_size` | the header value is not the size from `fstat` | none |
| 5 | `section_bounds` | some section's offset + length > file_size, or it starts inside the header | the section |
| 6 | `section_overlap` | two sections share a byte | the later section |
| 7 | `entry_counts` | an entry count or length is wrong: id_table length ≠ 16 × 128,256; sorted_index length ≠ 4 × 128,000; byte_table ≠ 1024; merge_table ≠ 16 × merge_count; special_table ≠ 24 × 256; a class section length ≠ 8 + 8 × its range_count | the section |

### Acceptance_Fixture schema (`tests/fixtures/acceptance.json`)

The file uses sorted keys, two-space indentation, `ensure_ascii=False`, UTF-8 and one final newline. It contains no timestamps, host names or absolute paths.

```json
{
  "answer_ids": [ ... ],
  "answer_text": "...",
  "attention_implementation": "eager",
  "checkpoint_sha256": {"model.safetensors": "...", "tokenizer.json": "...", "tokenizer_config.json": "..."},
  "date_string": "26 Jul 2024",
  "max_new_tokens": 128,
  "prompt": "What is the capital of Poland?",
  "prompt_id_count": 0,
  "prompt_ids": [128000, ...],
  "prompt_text": "<|begin_of_text|>...<|start_header_id|>assistant<|end_header_id|>\n\n",
  "stop_id": 128009,
  "torch_threads": 4,
  "versions": {"tokenizers": "0.21.0", "torch": "2.6.0+cpu", "transformers": "4.48.3"}
}
```

`prompt_id_count` is measured. `roadmap.md` expects 42, but M1 records whatever the template gives and does not assert 42.

### Tokenizer_Fixture schema (`tests/fixtures/tokenizer-cases.json`)

```json
{
  "tokenizer_sha256": "...",
  "tokenizers_version": "0.21.0",
  "cases": [
    {"index": 0, "category": "ascii-prose", "text": "...", "text_hex": "...",
     "pretokens_hex": ["...", "..."], "ids": [ ... ], "decoded": "..."}
  ]
}
```

### Tokenizer case source (`tools/tokenizer_cases.json`)

`{"cases": [{"category": "...", "text": "..."}]}`. The categories are `ascii-prose`, `polish`, `emoji`, `whitespace`, `numbers`, `code`, `contractions` and `special-tokens`. Starting set (24 cases; escapes are JSON escapes):

| Category | Texts |
| --- | --- |
| ascii-prose | `The quick brown fox jumps over the lazy dog.` · `What is the capital of Poland?` · `Hello, world! This is COBOTRON speaking.` |
| polish | `Zażółć gęślą jaźń.` · `Stolicą Polski jest Warszawa, a Kraków leży nad Wisłą.` · `ŁÓDŹ, ŚWIĘTOKRZYSKIE i Gdańsk` |
| emoji | `I love COBOL 🖥️❤️` · `Family: 👨\u200d👩\u200d👧\u200d👦 and flag 🇵🇱` · `😀😃😄 tears 😂` |
| whitespace | `col1\tcol2\t\tcol3` · `line one\r\nline two\r\n\r\n` · `   leading spaces and trailing   ` · `a\n\n\nb  \n c` |
| numbers | `Pi is 3.14159265358979` · `1234567890 and 0987654321` · `x=12345, y=-6789.0001` |
| code | `def main():\n    print(\"hi\")\n    return 0\n` · `IDENTIFICATION DIVISION.\nPROGRAM-ID. HELLO.\nPROCEDURE DIVISION.\n    DISPLAY 'HELLO'.\n    STOP RUN.\n` · `for (int i = 0; i < n; ++i) { y[i] += a * x[i]; }` |
| contractions | `It's what they'd've said, isn't it? We're sure you'll see I'm right.` · `DON'T SHOUT, YOU'RE LOUD; SHE'LL KNOW, I'VE SEEN, HE'D GO, IT'S MINE` · `HE'S here, it'\u017f odd, we'Re ok` (case-folded `'S` and `'Re`, and U+017F after an apostrophe, which the case-insensitive contraction alternative also matches) |
| special-tokens | `<\|begin_of_text\|><\|start_header_id\|>user<\|end_header_id\|>\n\nHi<\|eot_id\|>` · `Text with <\|eot_id\|> inside and <\|python_tag\|> too` |

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system-essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

Two kinds of quantification occur here:

- **"For all" over the one real checkpoint.** Examples are every tensor element, every token id, every merge and every Unicode scalar value. These are checked exhaustively in plain Python loops or numpy. Sampling would be weaker, and exhaustive checks are affordable.
- **"For all" over generated inputs.** Examples are header values, byte strings, presence states and JSON values. These use `hypothesis`, except the download plan's 15,625 presence states, which are enumerated in full.

The property reflection merged overlapping criteria: layout invariants into one property, reader single and double failures into one, and vocabulary round trip with reader round trip into one.

### Property 1: bfloat16 to float32 conversion is bit-exact

*For all* 146 tensors and *for all* row-major indices i of each, the 32-bit pattern at index i of the Weight_File tensor equals the 32-bit pattern of element i of the matching `model.safetensors` tensor after `torch.Tensor.float()`. Shapes are equal and no tensor is transposed or permuted.

**Validates: Requirements 8.2, 8.3, 8.7**

### Property 2: Weight_File layout invariants

*For all* header fields and *for all* Tensor_Directory entries and pairs of entries in the produced Weight_File:

- each field sits at its documented offset, with its documented type and value range;
- f64 fields bit-equal the `json`-parsed `config.json` values;
- every undocumented or reserved byte is zero;
- names follow Canonical_Order from their source names;
- data offsets are multiples of 64, increase strictly and do not overlap;
- padding is zero;
- byte length is 4 × product of the dims;
- the last tensor ends at `file_size`, which equals the `stat` size and exceeds 2^32;
- the stored `header_checksum` equals the Header_Checksum recomputed from the bytes, and the stored `payload_sha256` equals the SHA-256 of bytes [data_offset, file_size), recomputed in full by the test's own `hashlib` loop.

**Validates: Requirements 7.1, 7.3, 7.5, 7.6, 7.7, 7.8, 7.9, 7.10, 7.12, 8.1, 8.4**

### Property 3: The Header_Checksum matches its model, ignores the checksum fields and detects every single-byte change

*For all* byte strings s of length 0 to 20,000, `checksum(s)` (the documented loop) equals `checksum_closed_form(s)` (A = 1 + Σbⱼ mod P, B = n + Σ(n − j)·bⱼ mod P), and both halves are below P. *For all* contents of bytes 64 to 71 and 208 to 239 of the real covered range, `header_checksum` returns the same value. *For all* positions p in the 19,200-byte covered range of the real Weight_File outside bytes 64 to 71 and 208 to 239, and *for all* byte values v different from the byte at p, replacing that byte with v changes the Header_Checksum.

**Validates: Requirements 7.5, 15.4**

### Property 4: Weight header and directory codec round trip

*For all* header value sets drawn from the field types (u64 in [0, 2^64), i32 in [0, 2^31), any 64-bit pattern for f64 including NaN payloads and −0.0, any 32 bytes for each of `source_sha256` and `payload_sha256`) and *for all* directory entries (names of 1 to 63 printable ASCII characters, ndim 1 or 2, any u64 dims and offsets), `unpack(pack(x)) == x`, with f64 fields compared as bit patterns. *For all* values the converter writes for the real checkpoint, the Weight_Reader returns the same values.

**Validates: Requirements 9.4, 9.1, 7.2, 7.4**

### Property 5: The Weight_Reader names the earliest failing check

*For all* checks c in `CHECK_ORDER` (15 checks, `payload_checksum` last), a synthetic Weight_File corrupted by the catalogue corruption for c (which leaves every earlier check passing) is rejected with `WeightFormatError.check == c`, and no header or views are returned. This includes a single changed header or directory byte outside both checksum fields, rejected as `header_checksum`, and a single changed payload byte, rejected as `payload_checksum`. *For all* pairs (c1, c2) with c1 before c2 in `CHECK_ORDER`, a file with both corruptions applied is rejected with c1. *For all* catalogue cases, opening with `verify_payload=False` gives the same result as the default, except that the payload cases open successfully. The uncorrupted synthetic baseline opens with both settings. The real Weight_File is unmodified afterwards.

**Validates: Requirements 9.3, 9.5, 9.8, 9.9, 9.10**

### Property 6: Invalid safetensors headers are rejected with nothing written

*For all* mutations of the real safetensors header drawn from {add an extra name (including `lm_head.weight`), drop a canonical name, change one dim of a tensor, change a dtype}, and combinations of up to three of them, the Weight_Converter exits non-zero. Its output names every mutated tensor, and the destination directory listing and the SHA-256 of an existing Weight_File are unchanged.

**Validates: Requirements 8.5**

### Property 7: Atomic output never leaves a partial file

*For all* existing final-file contents (including absent), *for all* output lengths and *for all* failure points (an exception raised after k bytes, before or after `fsync`), `atomic_output` leaves the final file byte-identical to its previous state and no temporary file in the directory. *For all* runs without a failure, the final file holds exactly the bytes written. For the real Weight_Converter, a SIGTERM during the write, and a fake free-space value of size − 1, both leave the existing Weight_File unchanged and no temporary file.

**Validates: Requirements 14.6, 14.7, 14.10, 14.11, 11.10**

### Property 8: Tokenizer vocabulary round trip

*For all* ids 0 to 127,999, the Token_Bytes stored in the Tokenizer_File (non-empty, inside the `token_bytes` section), mapped through the GPT-2 byte-to-unicode table, equal the `tokenizer.json` token string. *For all* ids 128,000 to 128,255, the id table entry and the special table entry point to the same bytes, and those bytes are the UTF-8 of the `added_tokens` content. Read back through the Tokenizer_Reader, the `ignore_merges` flag and the regex bytes equal the `tokenizer.json` values.

**Validates: Requirements 10.3, 10.4, 11.5, 11.6, 13.1, 13.3**

### Property 9: Sorted_Index and byte table lookups

The Sorted_Index is a permutation of 0 to 127,999 whose Token_Bytes increase strictly. *For all* Regular_Tokens t, a binary search of the Sorted_Index for t's Token_Bytes returns t's id. *For all* byte values b from 0 to 255, byte table entry b is the id whose Token_Bytes is exactly the single byte b.

**Validates: Requirements 10.5, 10.6**

### Property 10: Merge_Table invariants and independence from the merge notation

*For all* Merge_Table entries:

- the ranks are exactly 0 to n − 1, and each entry's rank is the position of its (left, right) pair in the `tokenizer.json` merge list;
- entries increase strictly by (left, right);
- bytes(left) + bytes(right) = bytes(result), with all three ids Regular_Tokens;
- n equals the header's merge count and the length of the merge list.

*For all* synthetic byte-level vocabularies with merge lists written in any mix of `"a b"` strings and `[a, b]` lists, `build` produces the same Merge_Table as with the all-string notation.

**Validates: Requirements 11.1, 11.2, 11.3, 11.4, 11.12, 13.3**

### Property 11: Each Merge_Table check catches its own defect

*For all* choices of two entries with different ranks, swapping their ranks makes the rank check fail. *For all* adjacent entry pairs, swapping the two entries makes the sort-order check fail. *For all* entries and *for all* Regular_Token ids different from the entry's result, replacing the result makes the concatenation check fail. Each defect is reported by its own check.

**Validates: Requirements 11.13, 11.14**

### Property 12: Class tables are well formed

*For all* eleven tables and *for all* consecutive range pairs, start ≤ end, the next start is greater than the previous end + 1, and every code point is a Unicode_Scalar_Value. *For all* code points, at most one of the letter, number and whitespace tables contains it. Each Contraction_Letter_Set contains the ASCII lower and upper case forms of its letter.

**Validates: Requirements 12.1, 12.2, 12.3**

### Property 13: Class tables agree with the pinned pre-tokenizer (model-based)

*For all* 1,112,064 Unicode_Scalar_Values c, and for each of the eleven tables, membership of c in the table read from the Tokenizer_File equals the membership observed with that table's documented probes using the pinned `tokenizers` package. *For all* c, the cross-check rows observed through the full loaded pre-tokenizer (s ∪ t ∪ m ∪ d, r ∪ v, e after r and after v, l in both positions) equal what the eight tables predict. Removing U+0020 from an in-memory copy of the whitespace table produces a disagreement at U+0020.

**Validates: Requirements 12.4, 12.5, 12.6, 12.7**

### Property 14: Tokenizer_Converter rejects malformed input without writing

*For all* single mutations of the real `tokenizer.json` drawn from a catalogue, the converter exits non-zero, prints the affected id, byte value, setting or merge position, and leaves the destination directory listing and any existing Tokenizer_File unchanged. The catalogue holds:

- a duplicated token's bytes;
- removing a single-byte token;
- a gap or duplicate in the vocabulary ids;
- an added token id out of range;
- a character outside the GPT-2 table;
- an empty token;
- every expected-configuration setting changed in turn;
- a merge with three parts, an unknown part, an unknown concatenation, or a repeated pair;
- an added token with `special` false, or `lstrip`, `rstrip`, `single_word` or `normalized` true, or text equal to a Regular_Token.

The mutated position is chosen by a seeded generator.

**Validates: Requirements 10.7, 11.7, 11.8, 11.9, 11.10**

### Property 15: The Tokenizer_Reader rejects corrupted files by check and section

*For all* checks in `READER_CHECKS` and *for all* sections that a check can affect (chosen with a seeded generator), a copy of the real Tokenizer_File corrupted for that check is rejected with that check name and section, and no data is returned.

**Validates: Requirements 13.2, 13.6, 13.7**

### Property 16: Config field matching rules

*For all* expected values (bool, int, float, str) and *for all* JSON scalar actual values, `matches` returns true exactly when one of these holds: both are bools and equal; both are non-bool numbers and numerically equal (`500000` vs `500000.0`, `1e-05` vs `1e-5`); both are strings and equal, including case.

**Validates: Requirements 6.2**

### Property 17: Every broken config field is reported

*For all* non-empty sets of checked `config.json` fields (all single fields, and random sets of two or three), each changed to a different value of the same type, changed to a different type, or removed, the Config_Checker exits non-zero, prints a `MISMATCH` line and a failure line for exactly those fields, and prints no traceback. Invalid JSON and a missing file each produce one failure line with the path. The unmodified Checkpoint passes.

**Validates: Requirements 6.1, 6.3, 6.4, 6.5, 6.6, 6.9**

### Property 18: venv comparison reports exactly the differences

*For all* lock maps and installed maps (names in arbitrary case and with `-`, `_` or `.` separators, versions with or without a `+cpu` label on torch, with `pip` possibly present), `compare` returns:

- one mismatch per name pinned at a different version;
- one `missing` per pinned name that is not installed;
- one `not pinned` per installed name other than `pip` that is not in the lock;
- nothing else.

The check passes only when that list is empty, Python is 3.12 and torch has no CUDA version.

**Validates: Requirements 3.2, 3.4, 3.5**

### Property 19: The download plan follows the lock

*For both* lock shapes, and *for all* presence states of the six Checkpoint files, `plan` returns the results below. With a primary and a mirror entry there are 5^6 states (missing, matches primary only, matches mirror only, matches both, matches neither). With a mirror-only lock there are 3^6 states (missing, matches the mirror, matches no locked source).

- `Skip` exactly when every file is present and all of them match one common source in the lock;
- `Refuse` exactly when some present file matches no source in the lock, or no single source in the lock matches all present files;
- otherwise `Download` of exactly the missing files, from the common sources in lock order (only that source when exactly one matches the present files);
- for the mirror-only lock, every `Download` has the mirror as its only source and carries the note `not in checkpoint lock`, and no result names the primary.

`plan` performs no I/O. `load_lock` accepts both lock shapes and rejects a lock without a mirror entry, with two entries of one role, or with the primary after the mirror.

**Validates: Requirements 5.1, 5.2, 5.6, 5.9, 5.11, 5.12**

### Property 20: Token precedence and redaction

*For all* values of `HF_TOKEN` and of the `.hf_token` file content (absent, empty, whitespace-only, or a token), `read_token` returns the stripped environment value if it is non-blank, otherwise the stripped file value if that is non-blank, otherwise none. *For all* tokens and *for all* messages containing the token any number of times, `redact(message, token)` contains no occurrence of the token. With a fake session whose errors echo the request headers, no stdout, stderr or written file contains the token.

**Validates: Requirements 5.2, 5.8**

### Property 21: Conversion is deterministic

*For all* pairs of `make convert` runs on the same Checkpoint, with different `TZ` and `LC_ALL`, both output files are byte-identical. Each run creates new inodes. Neither the host name nor the absolute repository path occurs in the Weight_Header, the Tensor_Directory or the Tokenizer_File. In-process, *for all* repeated calls, `tokenizer_format.build` on the same input returns identical bytes.

**Validates: Requirements 14.1, 14.2, 14.3, 14.4, 14.5**

### Property 22: Format_Docs tables match the code layout and cover every byte

*For all* structures, the Markdown table under the structure's heading and the code's `Field` list agree row for row in name, offset, size, type and endianness, in both directions. The rows cover offsets 0 to size − 1 exactly once. *For all* single mutations of an in-memory copy of a table (change an offset, size, type or name; drop a row; add a row; break a column), the documentation consistency test reports that mutation. The tensor shapes and the 15-name check order listed in `docs/weight-format.md` equal `canonical_tensors()` and `CHECK_ORDER`, with `payload_checksum` last. *For all* single mutations of an in-memory copy of that list (drop, add, swap two names), the test reports the position and both names. The Weight_Header table includes `payload_sha256` at offset 208, and the worked Header_Checksum examples recompute to the documented values through `header_checksum`.

**Validates: Requirements 15.1, 15.2, 15.4, 15.5, 15.6, 15.7, 15.8, 9.8**

### Property 23: Greedy choice takes the lowest id among maxima

*For all* float32 logit vectors of length 1 to 512 (including vectors with repeated maximum values, −inf, and all values equal), `argmax_lowest(logits)` returns the smallest index i where `logits[i] == max(logits)`.

**Validates: Requirements 16.4**

### Property 24: Fixture serialization is canonical and write_fixture never clobbers

*For all* JSON-compatible fixture objects (nested dicts, lists, ints and non-ASCII strings), `serialize(json.loads(serialize(x))) == serialize(x)`, and the output is valid UTF-8 with sorted keys and exactly one trailing newline. *For all* combinations of existing file state (absent, equal content, different content) and new content, `write_fixture`:

- writes the new bytes through a temporary file and a rename when the file is absent or the content is equal;
- leaves the file unchanged, lists the differing field paths and exits non-zero when the content differs.

**Validates: Requirements 16.7, 16.10**

### Property 25: Tokenizer_Fixture invariants

*For all* cases in the Tokenizer_Fixture:

- the concatenated `pretokens_hex` decode to the input bytes;
- every id is in 0 to 128,255;
- *for all* Special_Token texts occurring k times in the input, that token's id occurs k times in `ids`;
- for cases without Special_Token text, `decoded` equals the input byte for byte.

**Validates: Requirements 17.2, 17.3, 17.6, 17.7**

### Property 26: Tokenizer case source validation

*For all* single-rule violations applied to the committed case list by a seeded generator (fewer than 20 cases, more than 40, an empty text, a text over 1024 bytes, a duplicate, invalid UTF-8 through a lone surrogate, a category with fewer than two cases, a category missing its content rule), the Fixture_Generator names that rule with the case index or category, exits non-zero and leaves the existing Tokenizer_Fixture unchanged.

**Validates: Requirements 17.1, 17.8**

### Property 27: Payload_Checksum round trip and single-byte detection

*For all* buffers of 0 to 4 MiB, *for all* ranges [start, end) inside them and *for all* chunk sizes from 1 byte to 1 MiB, `hash_payload(buf, start, end, chunk)` equals `hashlib.sha256(buf[start:end]).digest()`, and so does the converter's streaming payload hasher fed the same bytes split at arbitrary tensor and padding boundaries. *For all* positions p in [start, end) and *for all* byte values different from the byte at p, changing that byte changes the digest. Changing a byte outside [start, end) does not. On the real Weight_File, the stored `payload_sha256` equals the digest from both `hash_payload` (through `open_weights` with the default `verify_payload=True`) and the layout test's independent loop.

**Validates: Requirements 7.12, 9.3, 9.4, 9.11**

## Error Handling

Every program reports in one style: `<COMPONENT>: error: <what> <expected> <actual>` on stdout, exit status 1, and no traceback. All validation happens before any output file is created, so a refusal never leaves a temporary file behind.

| Situation | Component | Behaviour |
| --- | --- | --- |
| Not Ubuntu 24.04 | bootstrap | one warning line, continue |
| Package missing, no tty or user declines | bootstrap | print command, exit 1, sudo not invoked |
| `python3.12` missing, pip step fails | venv.sh | name the step, remove a newly created `.venv/`, exit 1 |
| Uninstall of an extra package fails | venv.sh | name the package, exit 1, no recheck |
| ruff missing or wrong version | make lint | print expected and installed versions, run no mode |
| cobc or link error | make toolchain-check | cobc diagnostics, test not run |
| sgemv_ result differs | test-toolchain | one line per element, RETURN-CODE 1 |
| Present checkpoint file matches no lock entry, or sources mixed | download | list files with actual and expected hashes, exit 1 before any network request |
| Primary: no token, 401, gated, network error, 60 s without data | download | `DOWNLOAD: primary source unavailable: <reason>`, then the mirror (unless criterion 9 pins one source) |
| Lock has no primary entry, files missing | download | `DOWNLOAD: primary source unavailable: not in checkpoint lock`, no request to the primary, mirror only; a mirror failure prints one `DOWNLOAD: error:` line and exits 1 |
| No HF_Token or no gated access when creating the lock | lock_checkpoint | `LOCK: primary not locked: <reason>`, mirror-only lock written, no prompt |
| Downloaded hash mismatch | download | print hashes, keep the file out, exit 1, no fallback |
| Ctrl-C or SIGTERM | download, converters | `Interrupted` → `finally` cleanup of temp dir or file → exit 130 or 143 |
| config.json missing, invalid JSON or mismatching | check-config | every check printed, `CONFIG CHECK: FAILED` with a list, exit 1; `make convert` stops before the converters |
| Checkpoint file missing at convert | convert.sh | name the file, point to `make download`, exit 1 |
| safetensors names, shapes, dtypes or count wrong | convert_weights | list every offender, exit 1, nothing created |
| Not enough free space (real or `COBOTRON_FAKE_FREE_BYTES`) | convert_weights | `need <n> bytes, available <m> bytes`, exit 1 before the temp file. A value that is not a decimal integer is a usage error (exit 2). |
| tokenizer.json config, vocab, merges or added tokens wrong | convert_tokenizer | list every problem, exit 1, nothing created |
| `e` or `l` probe positions disagree | convert_tokenizer | `TOKENIZER: error: contraction letter <x> differs between positions at U+XXXX`, exit 1 |
| Corrupted Weight_File or Tokenizer_File | readers and inspectors | `WeightFormatError` or `TokenizerFormatError` naming the first failing check (and section); inspectors print one line and exit 1 |
| Tensor data changed after conversion | Weight_Reader | `WeightFormatError("payload_checksum", "stored <hex> computed <hex>")` after every other check passed; not detected with `verify_payload=False`, so the inspector does not report it |
| Lock mismatch, missing template, prompt checks, non-f32 parameter, no EOS within 128 tokens, generate() disagrees with the loop | make_fixtures | name the check or reason, exit 1, fixture not written |
| Existing fixture differs | make_fixtures | list differing fields, exit 1, file untouched |
| Precondition missing at `make test` | run-tests.sh | list items with the make target that fixes each, exit 1, no tests run |
| A driver fails, lacks its pass line or prints `SKIP` | run-tests.sh | `<name>: FAILED`, continue, final `M1 TESTS: FAILED: <names>` |

Python entry points wrap `main()` in a handler that catches `Exception`, prints `<COMPONENT>: error: <type>: <message>` (redacted in the Downloader) and exits 1. This rule does not apply to test drivers. A traceback in a driver is a failure, and the runner reports it through the missing pass line.

## Testing Strategy

### Test layers

- **Exhaustive artifact checks** (plain Python and numpy) on the real converted files: Properties 1, 2, 8, 9, 10, 12, 13 and 25, and the real-file part of Property 27. They cover every element, id, merge and scalar value, and every payload byte through the full SHA-256, with no sampling.
- **Property-based tests with `hypothesis`** (pinned in `requirements.lock`, as `tech.md` lists) for pure functions with generated inputs: Properties 3, 4, 6, 7, 11, 14, 15, 16, 17, 18, 20, 22, 23, 24, 26 and the buffer part of 27. Property 19 is enumerated exhaustively instead: 15,625 states for the two-source lock and 729 for the mirror-only lock. Property 5 runs over the whole corruption catalogue and all 105 ordered pairs of checks.
- **Example and edge-case checks** inside the same drivers, for fixed behaviour: output line formats, the pass lines, the inspector output and the five named special tokens.
- **Integration tests** in shell for the cross-process behaviour: convert determinism, SIGTERM during conversion, fixtures determinism and repo hygiene.
- **Smoke checks** as task gates: `make help`, `make bootstrap`, `make venv`, `make venv-check` and `make download` on this machine.

No property-based library is written from scratch. `hypothesis` runs without pytest: each driver calls the `@given`-decorated functions directly and turns a `hypothesis` failure, which includes the falsifying example, into a `Run.check` failure.

Settings for every hypothesis property, set once in `tests/python/harness.py`:

```python
PBT = settings(max_examples=200, derandomize=True, database=None, deadline=None,
               suppress_health_check=[HealthCheck.too_slow])
```

`derandomize=True` makes every run use the same examples. That keeps the results reproducible and `make test` deterministic. `database=None` writes nothing to `.hypothesis/`. Every property test runs at least 100 examples (200 here). The seeded generators that do not use hypothesis, in Properties 14, 15, 17 and 26, use `random.Random(20241102)`.

Each property test carries a comment tag in this format:

```python
# Feature: m1-toolchain-conversion, Property 3: The Header_Checksum matches its model, ignores the checksum fields and detects every single-byte change
```

Each correctness property is implemented by one property test function, in the driver listed below.

### Drivers in the M1_Test_Suite (`make test`, in this order)

| Driver | Properties and checks | Notes |
| --- | --- | --- |
| `build/test-toolchain` (via `make toolchain-check`) | Requirement 2 | runs with 1 and then 4 OpenBLAS threads |
| `make lint` | Requirement 4 | |
| `tests/integration/repo-hygiene.sh` | Requirement 19 | `git check-ignore`, `git ls-files --error-unmatch`, `git ls-files -s` with `git cat-file -s` for sizes, `git grep --cached -l -F -e "$token"` (prints only paths) |
| `test_config_check.py` | P16, P17 | mutated copies in a temp dir, run as subprocesses of `tools.check_config` |
| `test_weight_layout.py` | P2, P3, Requirement 7 examples | reads raw bytes with its own `struct` parsing against the Field tables, independent of `open_weights`; recomputes the Payload_Checksum with its own `hashlib` loop over a read-only mmap (about 4 s) |
| `test_weight_content.py` | P1, P6, Requirement 8 examples | opens the Weight_File with `open_weights` and the default `verify_payload=True`, so every `make test` verifies the Payload_Checksum through the Weight_Reader (Requirement 9 criterion 11); then streams in 8,192-row blocks: `safe_open(...).get_slice(name)[r0:r1].float().view(torch.int32)` against the reader view as `uint32`; first difference reported with its index and both hex patterns |
| `test_weight_reader.py` | P4, P5, P27, Requirement 9 examples | synthetic sparse Weight_Files, see below; the real-file round trip of P4 opens with `verify_payload=False` |
| `test_tokenizer_vocab.py` | P8 (vocab part), P9, P14 | mutations run the converter as a subprocess with `--out` in a temp dir. Validation comes before probing, so each rejected run takes about 1 s. |
| `test_tokenizer_merges.py` | P10, P11 | P10's notation independence uses small synthetic vocabularies through `build` |
| `test_class_tables.py` | P12, P13 | re-measures with `classprobe` (multiprocess) and compares with the tables read by the Tokenizer_Reader; prints the first 20 disagreements as `U+XXXX <class> file=<0/1> tokenizers=<0/1>` |
| `test_tokenizer_reader.py` | P8 (reader part), P15, P21 (in-process part) | corrupted copies of the 8 MB file in a temp dir |
| `test_format_docs.py` | P22 | parses the six-column tables under each structure heading; imports only stdlib and `tools.*_format`, so it works without `models/` |
| `test_tokenizer_fixture.py` | P25, P26, Requirement 17 criterion 4 | regenerates with `make_fixtures --only tokenizer --out-dir <tmp>` and compares bytes with the committed file |
| `test_acceptance_fixture.py` | P23, P24, Requirement 16 criterion 5 fields | checks every field; `prompt_id_count == len(prompt_ids)`; `prompt_ids[0] == 128000` (from constants); `stop_id` is in the generation_config EOS list; `answer_text` equals the `tokenizers` decode of `answer_ids`; the hashes equal the Checkpoint files |
| `tests/integration/convert-determinism.sh` | P21 | run 1 with `TZ=UTC LC_ALL=C`, run 2 with `TZ=Pacific/Auckland LC_ALL=C.UTF-8` inside `unshare --user --map-root-user --uts` with the host name set to `cobotron-det-host-<12 random hex>` (fails, never skips, if unshare is unavailable); `stat -c %i` inodes; `sha256sum`; `grep -a -F -c` for the fake host name, the real `hostname` when it is at least 6 bytes (a shorter one, such as this machine's one-letter `l`, matches tensor names and vocabulary by chance) and `$PWD` in the first 19,200 bytes of the Weight_File (`head -c`) and in the whole Tokenizer_File |
| `tests/integration/convert-interrupt.sh` | P7 | see below |

**Synthetic sparse Weight_Files for the Weight_Reader test.** The reader checks the real architecture and shapes, so a valid Weight_File is always 4,943,276,800 bytes. A corrupted copy of the real file would cost 4.9 GB of disk per case, and with 18 GB free that is not an option. The test therefore builds full-size sparse files whose payload is all zeros. `tests/python/synthetic_weights.py` does this with the converter's own code, so the synthetic header and directory are laid out exactly as the converter lays them out:

1. **Baseline bytes, in memory.** Header values come from `constants.py`, the f64 fields from the same constants the Config_Checker confirms, and `source_sha256` is the SHA-256 of `b"cobotron synthetic"`. The directory comes from `canonical_tensors()` and the converter's layout function. Both are packed with `pack_header` and `pack_dir_entry`. `payload_sha256` is the digest of 4,943,257,600 zero bytes, and `header_checksum` comes from `header_checksum()`. This gives 19,200 bytes.
2. **Zero-payload digest, cached.** The digest is computed by feeding one 64 MiB zero buffer to `hashlib.sha256` repeatedly, with no disk I/O, in about 3 s. It is stored in `build/test-cache/zero-payload-<length>.sha256`, keyed by the payload length so that a layout change cannot reuse a stale digest. Later runs read the cache. The baseline case below confirms the cached value, because it must open with `verify_payload=True`.
3. **One file per case.** For each case the test copies the baseline bytes, applies the patch, and recomputes `header_checksum` unless the case targets `header_checksum` itself. It writes the 19,200 bytes to `build/test-tmp/weights-<case>.bin`, calls `os.truncate` to the full size, and for payload cases `pwrite`s one byte into the payload. It then opens the file, checks the result, and deletes the file before the next case. `build/` is on the repository's file system, which is ext4 and supports sparse files.
4. **Disk guard.** After each file is created, the test requires `st_blocks * 512` below 1 MiB. If the file system has filled the holes, the test fails with `sparse files not supported` instead of using 4.9 GB. Each file allocates about 24 KB, or one more 4 KB block for a payload case.

The corruption catalogue. Each case leaves every earlier check passing:

| Check | Corruption |
| --- | --- |
| magic | byte 0 set to `X` |
| format_version | 2 |
| header_size | 1024 |
| dtype | 2 |
| tensor_count | 145 |
| directory_layout | entry size 120 |
| file_size | field + 64 |
| header_checksum | (a) low bit of the stored field flipped; (b) one byte of entry 7's name changed, checksum not recomputed |
| architecture | hidden_size 2047 |
| canonical_order | names of entries 1 and 2 swapped |
| alignment | entry 5 offset + 4 |
| byte_length | entry 3 length − 64 |
| overlap | entry 10 offset set to entry 9's |
| bounds | last entry offset set to `file_size` |
| payload_checksum | (a) byte at `data_offset` set to `01`; (b) last byte of the file set to `80` |

Case 8(b) is the "single byte changed in the Weight_Header or Tensor_Directory" case of Requirement 9 criterion 5, and the two payload cases are its "single byte flipped in the tensor data region" case.

**Run time.** Every case that fails before check 15 reads only 19,200 bytes and takes milliseconds. That covers 15 of the 17 single cases, all 105 ordered pairs (the earlier check always fails first) and all `verify_payload=False` runs. Only three opens hash the payload: the baseline and the two payload cases. Reading a hole returns zero pages without disk I/O, so each takes about 3 to 4 s. The Weight_Reader test therefore takes about 12 to 15 s, plus about 3 s on the first run to fill the digest cache.

**The real file stays untouched.** The test never opens `models/cobotron/weights.bin` for writing. It records `st_ino`, `st_size` and `st_mtime_ns` before and after and requires them to be equal. The real-file round trip of Property 4 opens it with `verify_payload=False`, because the content test already hashes the payload in the same `make test` run.

**Convert interrupt test.**

1. Hash the existing `weights.bin`.
2. Start `tools.convert_weights` in the background.
3. Poll until `models/cobotron/.weights.bin.tmp-*` exceeds 256 MiB.
4. `kill -TERM`, then `wait`.
5. Assert: exit status 143; no temp file; same hash.
6. Run with `COBOTRON_FAKE_FREE_BYTES=$((size - 1))`. Assert: non-zero exit; both byte counts in the output; no temp file appeared (checked by listing during and after); same hash.
7. Run `$PY tests/python/check_atomic.py` (the P7 hypothesis property on small files, printing `CHECK-ATOMIC: ok`) and require its line.

Expected run time of `make test` on this machine is about 7 to 9 minutes. Most of it is the two conversions in the determinism test, plus about 1 minute for the weight content test (including one Payload_Checksum), 20 to 40 seconds for the class agreement test, about 4 s for the layout test's independent Payload_Checksum and 12 to 15 s for the Weight_Reader test.

### Task-gate tests outside `make test`

Requirement 18 criterion 2 fixes the suite, so these run as the closing command of their tasks. Each prints a pass line in the same format:

| Test | Covers | Pass line |
| --- | --- | --- |
| `tests/integration/bootstrap-cases.sh` | Requirement 1: stub `dpkg-query`, `sudo` and `apt-get` on `PATH`; `COBOTRON_OS_RELEASE` override; tty cases through `script -qec` | `BOOTSTRAP-CASES TESTS: all passed` |
| `tests/python/test_venv_check.py` | P18 | `VENV-CHECK TESTS: all passed` |
| `tests/integration/lint-cases.sh` | Requirement 4 criteria 2, 4 and 5, with `LINT_DIRS` pointed at temp dirs holding a check-only offender and a format-only offender | `LINT-CASES TESTS: all passed` |
| `tests/python/test_download_plan.py` | P19, P20, and the error classification with a fake session. The fake session also runs `main()` with a mirror-only lock: it records that no URL for the primary was requested, that `DOWNLOAD: primary source unavailable: not in checkpoint lock` is printed, and that a failing mirror gives exactly one `DOWNLOAD: error:` line and exit 1 (Requirement 5 criterion 11) | `DOWNLOAD-PLAN TESTS: all passed` |
| `tests/integration/toolchain-mismatch.sh` | Requirement 2 criteria 4 and 5: builds a copy of the test with one expected literal changed, and a copy with a syntax error, into `build/` | `TOOLCHAIN-MISMATCH TESTS: all passed` |
| `tests/integration/fixtures-determinism.sh` (`make test-fixtures-determinism`) | Requirement 16 criterion 7 | `FIXTURES-DETERMINISM TESTS: all passed` |

### Design decisions within the requirements

- `make convert` always regenerates both files.
- The refuse-on-difference rule of Requirement 16 criterion 10 also applies to the Tokenizer_Fixture.
- The Weight_Reader has checks beyond the list in Requirement 9 criterion 3: `directory_layout`, and `tensor_count` placed before the Header_Checksum. The Tokenizer_Reader has a `header_size` check.
- `tools/lock_checkpoint.py` needs network access. It locks the primary only with an HF_Token that has gated access, and otherwise writes a mirror-only lock without asking (Requirement 5 criterion 12).
