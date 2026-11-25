# Design Document

## Overview

M9 is the final milestone: it turns a fresh clone into a working `scripts/cobotron-tui.sh` session and documents the project. It ships four deliverables and changes no runtime behaviour and no COBOL:

1. **`install.sh`** at the repository root: a shell orchestrator that runs the four existing make steps in order (`make bootstrap`, `make download`, `make convert`, `make build/cobotron`), announcing each and stopping on the first failure.
2. **`tests/integration/install-cases.sh`**: the Install_Smoke_Test, a fast case-based driver (modelled on `tests/integration/bootstrap-cases.sh`) that stubs every step and proves ordering, stop-on-failure, and that no token value leaks.
3. **`README.md`**: the first real README, covering what COBOTRON is, requirements, install, download, convert, build, run, known limits, and the license.
4. **Lint**: the existing `make lint` target (`ruff check` + `ruff format --check`), already wired into the M1 suite, is kept and documented. M9 adds no new linter.

A fifth deliverable is opt-in and sits outside the default gate: the `make test-install` live end-to-end acceptance target, which runs the real `./install.sh` from a fresh checkout and asserts a built `build/cobotron`. It is deliberately not part of `make test`, so the default gate stays fast and offline; it is an addition for on-demand install confidence, not a change to the four-deliverable framing above or to the clean-clone gate.

The design's guiding constraint is that `install.sh` is purely an orchestrator. Every piece of real logic (package install, download with lock verification and token redaction, the pre-convert missing-file check, SHA-256 checks, the COBOL build) already lives in a make target or a `tools/`/`scripts/` file and is tested there. `install.sh` adds only the sequencing, the per-step announcements, and the stop-on-failure. Because every step is run the same way, it owns none of the steps' internal checks.

No COBOL is touched in M9, so no one-sentence COBOL-feature notes apply: `install.sh` and `install-cases.sh` are shell, the README is documentation.

### Mapping of deliverables to requirements

| Deliverable | Requirements satisfied |
| --- | --- |
| `install.sh` step order + per-step begin message + success exit | R1 (all), R3.1, R3.4, R4.1, R4.2 |
| `install.sh` stop-on-failure | R2 (all), R4.4 |
| `install.sh` no token handling | R3.2, R3.3 |
| Reliance on `scripts/convert.sh` for the missing-file stop | R4.2, R4.3, R4.4 |
| `README.md` | R5, R6, R7, R8 (all) |
| Keep/document `make lint` | R9 (all) |
| `tests/integration/install-cases.sh` | R10 (all) |
| One new row in `scripts/run-tests.sh` TESTS table + existing `make test` | R11 (all) |
| `test-install` (Makefile target, opt-in) | R12 (all) |

## Architecture

### Component diagram

```mermaid
flowchart TD
    User["new user (fresh clone)"] -->|"./install.sh"| Install["install.sh (orchestrator)"]
    Install -->|"$MAKE_CMD bootstrap"| Bootstrap["make bootstrap -> scripts/bootstrap.sh"]
    Install -->|"$MAKE_CMD download"| Download["make download -> tools/download.py"]
    Install -->|"$MAKE_CMD convert"| Convert["make convert -> scripts/convert.sh"]
    Install -->|"$MAKE_CMD build/cobotron"| Build["make build/cobotron -> cobc link"]
    Build --> Bin["build/cobotron"]
    Bin -->|"scripts/cobotron-tui.sh"| Run["green-screen TUI session"]

    Smoke["tests/integration/install-cases.sh"] -.->|"MAKE=<stub>"| Install
    RunTests["scripts/run-tests.sh (M1 suite)"] -->|"new TESTS row"| Smoke
    MakeTest["make test (test-m1..test-m5)"] --> RunTests
```

Solid arrows are the real install path; dashed arrows are the test harness. `install.sh` never talks to apt, the network, the converters, or `cobc` directly: it only invokes make targets, so substituting `make` substitutes every step at once.

### Order of execution and failure handling

`install.sh` runs the four Install_Steps strictly in order (R1.1). Each step is handled uniformly:

1. Write a begin message naming the step to **stdout** (R1.7).
2. Run the step's make target.
3. Check the exit status explicitly. On non-zero, write a message naming the failed step to **stderr** (R2.2) and exit with a non-zero status (R2.3), running no later step (R2.1).

On reaching the end with every step having succeeded, write a final success message to stdout and exit 0 (R1.6).

This uniform treatment is the mechanism behind Decision A: `install.sh` performs no six-file scan of its own. The Convert_Step (`scripts/convert.sh`, run by `make convert`) already checks that every checkpoint file is present before it writes anything, printing `CONVERT: missing <path>` and `CONVERT: run 'make download' first` to output and exiting non-zero (R4.3, existing behaviour). When that happens, `make convert` returns non-zero, and `install.sh`'s generic stop-on-failure surfaces it: it names the failed convert step on stderr, runs no build step, and exits non-zero (R4.4). Duplicating the scan in `install.sh` would reimplement what `scripts/convert.sh` owns and contradict R3-style single-ownership, so it is explicitly not done (R4.2).

### Stub mechanism (Decision: `MAKE` override)

R10.1 allows the smoke test to replace each step with a stub "placed first on PATH or selected by an environment override". The design chooses the **`MAKE` environment override**: `install.sh` invokes every step through `MAKE_CMD="${MAKE:-make}"`, exactly the override pattern already in `scripts/convert.sh` and `scripts/run-tests.sh`. The smoke test sets `MAKE=<stub>` to replace all four steps with one logging stub.

Rationale for the `MAKE` override over a PATH stub:

- **Consistency with the repo.** `scripts/convert.sh` and `scripts/run-tests.sh` already select make through `${MAKE:-make}` / `MAKE_CMD`; `install.sh` matches them, and the smoke test uses the same injection the M1 suite uses to pass `MAKE="$(SUBMAKE)"` into `scripts/run-tests.sh`.
- **No need to shadow the real `make`.** A PATH stub would have to shadow the system `make` binary and risk the stub being bypassed if any sub-step re-invoked `make` by absolute path. One variable, read once, is simpler and leaves the real `make` untouched for anything the test does not intend to stub.

The PATH-stub approach remains valid per R10.1; it is simply not the chosen one. (`bootstrap-cases.sh` uses PATH stubs because it stubs `dpkg-query`/`sudo`/`apt-get`, which have no single override variable; `install.sh` has exactly one external command family, make, with an established override.)

### Hooking the smoke test into `make test` (Decision B)

The milestone gate is `make test`, which runs `test-m1 … test-m5` in order and must still end with `M5 TESTS: all passed`. Adding a trailing `test-m9` target would change that final line, so it is not done.

Instead the Install_Smoke_Test is folded into the **M1 suite** the same way `make lint` is, by adding one row to the here-doc `TESTS` table in `scripts/run-tests.sh`, in the existing `name|command|expected-final-line` format:

```
install-smoke|tests/integration/install-cases.sh|INSTALL-SMOKE TESTS: all passed
```

It is placed with the other integration-shell checks, immediately after the existing `repo-hygiene` row:

```
toolchain|...|TOOLCHAIN TESTS: all passed
lint|...|LINT: ok
repo-hygiene|tests/integration/repo-hygiene.sh|REPO-HYGIENE TESTS: all passed
install-smoke|tests/integration/install-cases.sh|INSTALL-SMOKE TESTS: all passed
config-check|...|CONFIG-CHECK TESTS: all passed
...
```

`scripts/run-tests.sh`'s loop simply iterates the table rows, runs each command, and checks each row's own final line; the suite's own final line is still `M1 TESTS: all passed`. So adding a row changes neither the M1 suite's final line nor `make test`'s final `M5 TESTS: all passed` (R11.2, R11.3). **This one new table row is the only change to `scripts/run-tests.sh`; nothing else in that file changes.** No new make target participates in the gate's final-line chain.

Optionally, a small convenience phony target `test-install-smoke` may be added to the Makefile that just runs the script (`@bash tests/integration/install-cases.sh`), mirroring how the existing `test-m8b-*` targets wrap their `tests/integration/*.sh` scripts, for use as a per-task gate. It is optional and does **not** participate in the `make test` final-line chain.

## Components and Interfaces

### `install.sh` (repository root)

Shell script, `set -u`, no `set -e` (each step's status is checked explicitly, so an uncaught non-zero from an unchecked command cannot silently skip the stop-on-failure logic). Mirrors the repo's root-resolution and make-override idioms.

- **Root resolution.** `install.sh` lives at the repository root, so it resolves its own directory and `cd`s there, so it works from any current directory: `ROOT="$(cd "$(dirname "$0")" && pwd)"; cd "$ROOT"`. (This is the `scripts/cobotron-tui.sh` `ROOT="$(cd "$(dirname "$0")/.." && pwd)"` idiom adjusted for a script that sits at the root rather than in `scripts/`.)
- **Make override.** `MAKE_CMD="${MAKE:-make}"`, as in `scripts/convert.sh` and `scripts/run-tests.sh`.
- **Steps.** An ordered list of `name target` pairs: `bootstrap bootstrap`, `download download`, `convert convert`, `build build/cobotron`. The build target is `build/cobotron`, **not** a bare `make` (a bare `make` prints help because the Makefile sets `.DEFAULT_GOAL := help`).
- **Per-step loop.** For each step in order: print the begin message, run `$MAKE_CMD <target>`, capture `$?`, and on non-zero print the failed message to stderr and exit non-zero immediately.
- **No token handling.** `install.sh` never reads, prints, or passes `HF_TOKEN` or `.hf_token`; the token logic and its redaction stay entirely in `tools/download.py` (R3.2, R3.3). The download step is the single line `$MAKE_CMD download`; install.sh performs no fetch of its own (R3.1) and computes no SHA-256 (R3.4).

Message format, consistent with the repo's `BOOTSTRAP:` / `CONVERT:` / `DOWNLOAD:` prefix style:

| Event | Stream | Line |
| --- | --- | --- |
| Begin bootstrap | stdout | `INSTALL: bootstrap` |
| Begin download | stdout | `INSTALL: download` |
| Begin convert | stdout | `INSTALL: convert` |
| Begin build | stdout | `INSTALL: build/cobotron` |
| Step failed (e.g. convert) | stderr | `INSTALL: convert failed` |
| All steps succeeded | stdout | `INSTALL: done` |

The begin message names the step and is written before the step runs (R1.7); the failure message names the failing step and is written to stderr (R2.2).

Pseudocode of the control flow:

```sh
set -u
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT" || exit 1
MAKE_CMD="${MAKE:-make}"

# name  target
run_step() {
    local name=$1 target=$2
    echo "INSTALL: $name"              # begin, stdout (R1.7)
    if ! "$MAKE_CMD" "$target"; then   # run the step (R1.2-R1.5)
        echo "INSTALL: $name failed" >&2   # (R2.2)
        exit 1                              # stop, non-zero (R2.1, R2.3)
    fi
}

run_step bootstrap        bootstrap        # R1.1 order
run_step download         download
run_step convert          convert
run_step "build/cobotron" build/cobotron

echo "INSTALL: done"       # (R1.6)
exit 0
```

(The `name` used for the build step's messages is `build/cobotron` so the begin and failure lines name the actual step/target.)

### `tests/integration/install-cases.sh` (the Install_Smoke_Test)

A case-based shell driver in the style of `tests/integration/bootstrap-cases.sh`: a temp work dir, a make stub, a small `new_case` / `expect_*` / `show_on_failure` harness, a case count, and a final result line. It completes in well under a minute (R10.6): every run is the four-step loop against a stub that does nothing but log and exit, with no model load, no download, and no real converter or compiler (R10.5).

**The make stub.** A single executable written into the temp dir and selected with `MAKE=<stub>`. It appends the target it was called with to a state log file (`$STATE_DIR/targets.log`, one target per line, in call order) and exits with a per-target configurable status taken from an environment variable, defaulting to 0:

```sh
#!/usr/bin/env bash
target="$1"                         # install.sh calls: <stub> <target>
echo "$target" >> "$STATE_DIR/targets.log"
# STUB_FAIL names the target that should fail (empty = none).
if [ "$target" = "${STUB_FAIL:-}" ]; then
    echo "stub: $target failing" >&2
    exit "${STUB_FAIL_STATUS:-1}"
fi
exit 0
```

Because `install.sh` invokes `"$MAKE_CMD" "$target"`, the stub receives exactly the target name as `$1`, so the log records the real invocation order.

**Harness helpers** (mirroring `bootstrap-cases.sh`): `new_case <name>` resets `$STATE_DIR` and clears overrides; `env_run` runs `install.sh` with `MAKE="$STUB" STATE_DIR=... STUB_FAIL=... STUB_FAIL_STATUS=...` and captures combined and separated output; `expect_status`, `expect_nonzero`, `expect_line`, `expect_no_line`, and a `expect_targets` helper comparing `targets.log` to an expected sequence; `show_on_failure` dumps output on a newly failed case. Standard output and standard error are captured separately where a case needs to assert the stream (begin on stdout, failure on stderr).

**Concrete cases:**

| Case | Setup | Assertions | Requirements |
| --- | --- | --- | --- |
| all-succeed order | `STUB_FAIL` unset | exit 0; `targets.log` is exactly `bootstrap`, `download`, `convert`, `build/cobotron`; a begin line `INSTALL: <step>` for each step; final `INSTALL: done` | R10.2, R10.4; R1.1, R1.6, R1.7 |
| bootstrap fails | `STUB_FAIL=bootstrap` | exit non-zero; `targets.log` is exactly `bootstrap` (no later step); stderr has `INSTALL: bootstrap failed` | R10.3, R10.4; R2.1-R2.3 |
| download fails | `STUB_FAIL=download` | exit non-zero; `targets.log` is `bootstrap`, `download`; stderr has `INSTALL: download failed` | R10.3, R10.4; R2.1-R2.3 |
| convert fails | `STUB_FAIL=convert` | exit non-zero; `targets.log` is `bootstrap`, `download`, `convert`; stderr has `INSTALL: convert failed`; no `build/cobotron` in log | R10.3, R10.4; R2.1-R2.3, R4.4 |
| build fails | `STUB_FAIL=build/cobotron` | exit non-zero; `targets.log` is all four; stderr has `INSTALL: build/cobotron failed` | R10.3, R10.4; R2.1-R2.3 |
| token-leak guard | `HF_TOKEN=COBOTRON-SENTINEL-TOKEN` set, a `.hf_token` containing a distinct sentinel present, `STUB_FAIL` unset | combined stdout+stderr never contains either sentinel; exit 0 | R3.3 (and R3.2 by construction) |

The convert-fails case drives `install.sh`'s generic stop-on-failure for the convert step; the real `CONVERT: missing …` behaviour and SHA-256 check stay owned and tested by `scripts/convert.sh` and `tools/download.py` and are not re-run in this fast smoke test (R4.2, R4.3 are existing tooling; Decision A).

**Final line.** On success the driver prints `INSTALL-SMOKE: <N> cases, <M> failures` and then, if `M` is 0, `INSTALL-SMOKE TESTS: all passed` and exits 0 (R10.7); otherwise it prints `INSTALL-SMOKE TESTS: FAILED` and exits non-zero. This matches the `BOOTSTRAP-CASES: N cases, M failures` / `… TESTS: all passed` convention of `bootstrap-cases.sh` and the test-driver convention in the project structure.

### `scripts/run-tests.sh` (edit)

The only change is the single new row in the here-doc `TESTS` table described in Decision B, placed immediately after the `repo-hygiene` row. No other line of `scripts/run-tests.sh` changes; the preconditions, the loop, the fixtures-unchanged check, and the `M1 TESTS: all passed` / `M1 TESTS: FAILED` endings are untouched.

### `README.md`

Replaces the single `# COBOTRON` line. Content/section layout (prose authored to include each required statement):

1. **Title and one-line description** — COBOTRON is a local inference runtime for Llama 3.2 1B Instruct written in GnuCOBOL (R5.1). Notes the only C used is OpenBLAS and glibc called straight from COBOL, and those calls live only in `cobol/blas.cob` and `cobol/platform.cob` (R5.2).
2. **Requirements** — target platform Ubuntu 24.04 (R5.3); the six required packages `gnucobol3`, `libopenblas-dev`, `python3.12`, `python3.12-venv`, `gcc`, `make` (R5.4). A wide terminal is recommended (forward reference to Known limits).
3. **Install** — run `./install.sh` (R6.1); one sentence that it orchestrates `make bootstrap`, `make download`, `make convert`, `make build/cobotron` in order and stops on the first failure.
4. **Model download** — the default path uses `make download` against the ungated `unsloth/Llama-3.2-1B-Instruct` mirror, needing no Hugging Face license acceptance and no token (R7.1). The optional Token_Mechanism is the `HF_TOKEN` environment variable or a `.hf_token` file at the repository root, used only for a gated primary source if one is ever added to `checkpoint-lock.json`, and not needed for the default path (R7.2). The Manual_Download_Fallback: when `make download` cannot reach the network, place the six files `config.json`, `generation_config.json`, `model.safetensors`, `tokenizer.json`, `tokenizer_config.json`, `special_tokens_map.json` into `models/Llama-3.2-1B-Instruct/` by hand (R7.3), then re-run `make download` or `make convert` so the SHA-256 check against the lock still runs (R7.4).
5. **Convert and build** — convert the model with `make convert` (R6.2); build the runtime with `make build/cobotron` (R6.3).
6. **Run** — run the terminal interface with `scripts/cobotron-tui.sh` (R6.4).
7. **Known limits** — the eight-row block logo is about 109 columns wide and wraps or does not fit on a terminal narrower than that, including an 80-column screen, so a wide terminal is recommended (R8.1); COBOL float arithmetic is slow, see `docs/benchmarks.md` for the measured numbers (R8.2).
8. **Development / tests** — one sentence that `make test` runs the M1–M5 suites and that `make lint` (`ruff check` + `ruff format --check` over `tools/` and `tests/python/`) runs as part of the M1 suite.
9. **License** — COBOTRON is distributed under the MIT License (as stated in the repository `LICENSE` file) (R5.5).

### Lint (no code change)

R9 keeps the existing `make lint` target (Makefile) that runs `ruff check` and `ruff format --check` over `tools/` and `tests/python/` (R9.1), using the `ruff` version pinned in `requirements.lock` (R9.2), printing `LINT: ok` and exiting 0 on success (R9.5). It is already wired into the M1 suite through the `lint|...|LINT: ok` row of the `scripts/run-tests.sh` TESTS table, so a lint failure is a test failure (R9.3). M9 adds no new linter (R9.4). The README's Development section documents that lint runs under `make test`. No file changes for this requirement beyond the README mention.

### `test-install` (Makefile target, opt-in)

The Live_Install_Test is a `.PHONY` Makefile target `test-install` (R12.1) that runs the **real** `./install.sh` end to end — no stub, no `MAKE` override (R12.2). Because `install.sh` drives the four steps through `${MAKE:-make}` and the test passes no `MAKE`, the real `make bootstrap`, `make download`, `make convert`, and `make build/cobotron` all run against the real tooling. This is the complement of the stubbed smoke test: where `install-cases.sh` proves *order* and *stop-on-failure* with nothing real behind the steps, `test-install` proves the real targets actually produce `build/cobotron`.

After `./install.sh` returns, the target checks the outcome in two explicit steps:

1. A non-zero exit from `./install.sh` fails the target with a non-zero status (R12.4).
2. On a zero exit, it verifies `build/cobotron` exists and is an executable file with a `[ -x build/cobotron ]` test; if it is absent or not executable, the target fails with a non-zero status (R12.5).

On full success it prints the final line `INSTALL-LIVE TESTS: all passed` and exits 0 (R12.6), following the `<NAME> TESTS: all passed` driver convention used across the repo.

The recipe is a few shell lines in the Makefile, with no reliance on recipe-wide `set -e` (each status is checked explicitly), consistent with the existing aggregate `test-m*` recipes. It must be added to the Makefile's `.PHONY` list and given a `##` help description like the other targets. Illustrative shape (adjust to the repo's Makefile style):

```
test-install: ## Live end-to-end: run the real ./install.sh, assert build/cobotron is built
	@./install.sh || { echo "INSTALL-LIVE TESTS: FAILED (install.sh exit $$?)"; exit 1; }
	@[ -x build/cobotron ] || { echo "INSTALL-LIVE TESTS: FAILED (build/cobotron missing or not executable)"; exit 1; }
	@echo "INSTALL-LIVE TESTS: all passed"
```

**Opt-in, not in the gate (Decision B holds).** `test-install` is not added to the `make test` chain (R12.7): `make test` stays `test-m1 … test-m5` and ends with `M5 TESTS: all passed`. The `make test` chain makes no network request; `test-install` is the only test permitted network access and real time (R12.8). Nothing is added to the gate's final-line chain, consistent with Decision B.

**Honest runtime grounding.** The real steps are affordable to run on demand and behave predictably on an already-set-up machine:

- `scripts/bootstrap.sh` reports the six required packages present and exits 0 **without a sudo prompt** when they are installed and standard input is not a terminal (`make`'s recipe stdin is non-tty), prompting for sudo only when a package is actually missing (R12.9).
- `make download` (`tools/download.py`) prints `DOWNLOAD: checkpoint present, skipped` and makes **no network request** when the six checkpoint files are present and verified against the Checkpoint_Lock; it performs the full ~2.5 GB unsloth-mirror fetch only when files are absent (R12.10).
- `scripts/convert.sh` regenerates `weights.bin` and `tokenizer.bin` on every run, so the converter always runs (~a minute). This is expected behaviour of the existing convert step, not a defect of `test-install`.

**Scope of what it proves.** `test-install` is **integration confidence** that `install.sh` drives the real make targets through to a built, executable binary. It does not re-prove the download fetch, lock verification, or token redaction — those are already unit-tested in `tools/download.py` with a fake session — and it reimplements none of that logic. It observes only `install.sh`'s exit status and the presence and executability of `build/cobotron`.

**Relation to the Install_Smoke_Test.** The two tests are complementary and the smoke test is unchanged. The smoke test (`tests/integration/install-cases.sh`) is stubbed, fast, and part of `make test`; it proves step order and stop-on-failure without running anything real. `test-install` is unstubbed and opt-in; it proves the real targets actually build `build/cobotron`.

## Data Models

M9 has no persistent data model and no new file formats. The only structured data the design relies on already exists and is unchanged:

- **`checkpoint-lock.json`** — the single-source lock: one `unsloth/Llama-3.2-1B-Instruct` mirror entry, role `mirror`, no primary, at the pinned revision `5a8abab4a5d6f164389b1079fb721cfab8d7126c`, with the SHA-256 of each of the six checkpoint files. `make download` (via `tools/download.py`) uses it; `install.sh` never reads it.
- **The step table in `install.sh`** — an in-script ordered list of `(name, make-target)` pairs: `(bootstrap, bootstrap)`, `(download, download)`, `(convert, convert)`, `(build/cobotron, build/cobotron)`. This is the single source of the order (R1.1) and of each target name (R1.2–R1.5).
- **The stub's `targets.log`** — the smoke test's only state: a newline-separated list of the targets the make stub was called with, in call order, used to assert ordering and stop-on-failure.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all valid executions of a system — essentially, a formal statement about what the system should do. Properties serve as the bridge between human-readable specifications and machine-verifiable correctness guarantees.*

This feature is a shell orchestrator plus documentation. Its behaviour does not vary over a large input space: the step order is fixed and the only meaningful variation is which single step fails (four enumerable cases). Property-based testing with a PBT library is therefore **not** used here. The three lightweight invariants below are stated for traceability and are each verified by the enumerated/representative cases of the case-based Install_Smoke_Test (`tests/integration/install-cases.sh`), not by a new property-based-testing harness. README content (R5–R8) and the existing, already-tested `make lint` (R9) and clean-clone `make test` (R11) are not restated as properties.

### Property 1: Steps run in the fixed order when all succeed

*For all* runs of `install.sh` in which every step's make target exits zero, the sequence of make targets invoked is exactly `bootstrap`, `download`, `convert`, `build/cobotron`, each preceded by its begin message on stdout, and the run ends with the success message and exit status 0.

**Validates: Requirements 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7**

*Verified by:* the all-succeed order case in `install-cases.sh` (exhaustive — the order is fixed), asserting `targets.log` equals the four targets in order.

### Property 2: Stop on the first failing step

*For all* steps S among the four Install_Steps, when S's make target exits non-zero, `install.sh` invokes no step after S, writes a message naming S to stderr, and exits with a non-zero status.

**Validates: Requirements 2.1, 2.2, 2.3, 4.4**

*Verified by:* the four per-step failure cases in `install-cases.sh` (one per step, exhaustive over the domain), asserting `targets.log` stops at the failing target, the `INSTALL: <step> failed` line is on stderr, and the exit status is non-zero. The convert-fails case is the representative of R4.4's missing-file stop surfaced through generic stop-on-failure.

### Property 3: The token value never leaks into installer output

*For all* token values supplied through `HF_TOKEN` or a `.hf_token` file, running `install.sh` produces no stdout or stderr line containing that value.

**Validates: Requirements 3.2, 3.3**

*Verified by:* the token-leak guard case in `install-cases.sh`, which sets a sentinel `HF_TOKEN` and a sentinel `.hf_token` and asserts neither sentinel appears in the installer's combined output. (The redaction logic itself lives in and is tested by `tools/download.py`; `install.sh` never handles the token at all, so the guard confirms the orchestrator stays out of it.)

## Error Handling

`install.sh`:

- **A step exits non-zero.** The uniform per-step check catches it: the script prints `INSTALL: <step> failed` to stderr and exits non-zero without running later steps (R2.1–R2.3). This single path covers every failure mode of every step — missing packages (bootstrap), network or lock-verification failure (download), the missing-checkpoint-file stop or a converter failure (convert, R4.4), and a compile/link failure (build) — because `install.sh` only ever observes the step's exit status, never its internals.
- **Unset variable.** `set -u` makes a typo in a variable reference a hard error rather than a silent empty expansion, consistent with `scripts/bootstrap.sh`, `scripts/convert.sh`, and `scripts/run-tests.sh`.
- **No `set -e`.** The script checks each step's status explicitly, so it must not rely on `errexit`; this keeps the stop-on-failure logic in one visible place and avoids `set -e`'s pitfalls in conditionals.
- **Deliberately not handled by `install.sh`.** The missing-checkpoint-file message wording and SHA-256 verification (owned by `scripts/convert.sh` and `tools/download.py`), token redaction (owned by `tools/download.py`), and package detection (owned by `scripts/bootstrap.sh`). `install.sh` surfaces their failures through exit status only.

`install-cases.sh`:

- A case that produces unexpected output calls `show_on_failure` to dump the captured output, as in `bootstrap-cases.sh`, and increments the failure count; the driver still runs the remaining cases and exits non-zero at the end if any failed.
- The stub exits with `${STUB_FAIL_STATUS:-1}` for the targeted failing step, letting a case assert non-zero propagation without a real tool.

## Testing Strategy

PBT does not apply to this feature (shell orchestration + documentation; no pure function over a large input space), so there is no property-based-testing harness and no new PBT library. Testing is case-based and matches the existing repo conventions.

### Install smoke test (`tests/integration/install-cases.sh`) — R10, the fast gate

- Built in the `tests/integration/bootstrap-cases.sh` harness style: temp work dir with a `trap 'rm -rf "$WORK"' EXIT`, a make stub selected via `MAKE=<stub>`, `new_case` / `expect_*` / `show_on_failure` helpers, a case counter, and a final `INSTALL-SMOKE: N cases, M failures` line followed by `INSTALL-SMOKE TESTS: all passed` on success (R10.7).
- Cases: all-succeed order; one failure case per step (bootstrap, download, convert, build/cobotron); and a token-leak guard. These cover step order (R10.2), stop-on-failure and non-zero exit (R10.3), begin and failed-step messages (R10.4), and no token leak (R3.3).
- Every step is stubbed, so no real apt, download, convert, or compile runs and no model is loaded (R10.1, R10.5). The whole run is a handful of four-iteration loops against a trivial stub, finishing in well under a minute (R10.6).

### Milestone gate (`make test`) — R11, the clean-clone gate

- `make test` runs `test-m1 … test-m5` in order and ends with `M5 TESTS: all passed` (R11.1, R11.2), unchanged.
- The Install_Smoke_Test runs inside the M1 suite via the one new `install-smoke|tests/integration/install-cases.sh|INSTALL-SMOKE TESTS: all passed` row in the `scripts/run-tests.sh` TESTS table, so it is reached through `make test` without any new make target and without changing the gate's final line (R11.3, Decision B).
- Optional per-task convenience: a phony `test-install-smoke` make target that runs the script directly, mirroring the `test-m8b-*` wrappers; it is not part of the `make test` chain.

### Live end-to-end install (`make test-install`) — R12, opt-in, not in the gate

- The `.PHONY` `test-install` target runs the real `./install.sh` end to end with no stub and no `MAKE` override, so the real bootstrap, download, convert, and build steps all run (R12.1, R12.2).
- It asserts `build/cobotron` exists and is executable after a zero-exit install, fails on a non-zero install exit or a missing/non-executable binary, and prints `INSTALL-LIVE TESTS: all passed` on full success (R12.3–R12.6).
- It is opt-in, may access the network, and takes real time (the convert step alone is ~a minute). It is deliberately excluded from `make test` so the default gate stays fast and offline, and it is the only test permitted network access (R12.7, R12.8).
- It does not change the `make test` final-line chain: `make test` still runs `test-m1 … test-m5` and ends with `M5 TESTS: all passed` (R12.7), consistent with Decision B.

### Existing tests kept (R9, and the owners of the delegated logic)

- `make lint` (`LINT: ok`) stays wired into the M1 suite TESTS table; a lint failure is a test failure (R9.3). No new linter (R9.4).
- The behaviours `install.sh` delegates are already tested where they live: `scripts/bootstrap.sh` by `tests/integration/bootstrap-cases.sh`; `tools/download.py` (lock verification, skip/refuse, token redaction) by its own tests; `scripts/convert.sh` (the `CONVERT: missing …` stop and SHA-256 output) by the M1 suite. M9 does not re-test them in the smoke test; it only proves `install.sh` surfaces their exit status correctly.

### README (R5–R8)

Documentation content, verified by authoring review against the requirement list, not by an automated test. Every command and path named in the README (`./install.sh`, `make download`, `make convert`, `make build/cobotron`, `scripts/cobotron-tui.sh`, the six checkpoint files, `models/Llama-3.2-1B-Instruct/`, `docs/benchmarks.md`, the MIT license, the six packages) is a real entity in the repository.
