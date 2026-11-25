# Implementation Plan: M9 install and release

## Overview

Convert the feature design into a series of prompts for a code-generation LLM that
will implement each step with incremental progress. Make sure that each prompt
builds on the previous prompts, and ends with wiring things together. There
should be no hanging or orphaned code that isn't integrated into a previous step.
Focus ONLY on tasks that involve writing, modifying, or testing code.

M9 is the final milestone and it is **shell and docs only**: there is no COBOL
written or built, so there is no `cobc`/compile concern and no "build one program
at a time" note. It ships four deliverables and adds no new runtime component:

1. `install.sh` at the repository root — a **pure orchestrator** that runs the
   four existing make steps in order (`make bootstrap`, `make download`,
   `make convert`, `make build/cobotron`), announcing each and stopping on the
   first failure. Every piece of real logic (package install, download with lock
   verification and token redaction, the pre-convert missing-file stop, SHA-256
   checks, the COBOL build) already lives in a make target or a `tools/`/`scripts/`
   file and is tested there; `install.sh` adds only the sequencing, the per-step
   announcements, and the stop-on-failure, and owns none of the steps' internals.
2. `tests/integration/install-cases.sh` — the stubbed Install_Smoke_Test, the fast
   gate, modelled on `tests/integration/bootstrap-cases.sh`.
3. One new row in the `scripts/run-tests.sh` TESTS table wiring the smoke test into
   the M1 suite (Decision B); nothing else in that file changes.
4. `README.md` — the first real README.

A fifth deliverable is opt-in and sits outside the default gate: the
`make test-install` live end-to-end acceptance target, which runs the real
`./install.sh` from a fresh checkout and asserts a built `build/cobotron`. It is
deliberately **not** part of `make test`, so the default gate stays fast and
offline; it is an addition for on-demand install confidence, not a change to the
four-deliverable framing above.

The plan follows a strictly linear order so each task's gate can run against the
file the previous task created: `install.sh` first (1.1), then the smoke test that
drives it (1.2), then the suite row that runs the smoke test (2.1), then the README
and the clean-clone milestone gate that needs every deliverable in place (2.2).

The implementation language is **shell** for `install.sh` and the smoke test, a
**one-line edit** to the shell `scripts/run-tests.sh`, and **Markdown** for the
README. No COBOL, no Python, no C: M9 touches no `.cob` file and adds no new
foreign call.

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<command>` -> last line `<line>`,
  exit 0". The task is done only after the gate has run and its last lines and
  exit code are shown. A clean compile or the mere existence of a file is never a
  gate — the printed line must prove behaviour.
- Every gate is a `make` command or a direct run of the shell driver the task
  wrote. Documentation is updated in the same task that changes behaviour.
- If a task changes a behaviour a test currently asserts, the matching test update
  rides in the **same** task.

## Tasks

- [ ] 1. Installer and its smoke test

  - [ ] 1.1 Write `install.sh` (the orchestrator)
    - Create `install.sh` at the repository root exactly as the design's
      "`install.sh` (repository root)" section and its pseudocode specify:
      `set -u` (no `set -e`), `ROOT="$(cd "$(dirname "$0")" && pwd)"; cd "$ROOT"`,
      `MAKE_CMD="${MAKE:-make}"`, and a `run_step name target` helper that prints
      `INSTALL: <name>` to stdout, runs `"$MAKE_CMD" "$target"`, and on non-zero
      prints `INSTALL: <name> failed` to stderr and `exit 1`. Then four calls in
      order: `run_step bootstrap bootstrap`, `run_step download download`,
      `run_step convert convert`, `run_step build/cobotron build/cobotron`; then
      `echo "INSTALL: done"` and `exit 0`. The build step's name is
      `build/cobotron` so its begin and failure lines name the actual target, and
      the target is `build/cobotron` (never a bare `make`, which would print help
      because `.DEFAULT_GOAL := help`). `install.sh` does **no** six-file scan
      (Decision A: the Convert_Step owns the missing-file stop) and **no** token
      handling (it never reads, prints, or passes `HF_TOKEN` or `.hf_token`; that
      logic and its redaction stay entirely in `tools/download.py`). Make the file
      executable (`chmod +x install.sh`).
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 2.1, 2.2, 2.3, 3.1, 3.2, 3.4, 4.1, 4.2, 4.4_
    - _Design: "Components and Interfaces → `install.sh` (repository root)"; "Order of execution and failure handling"; "Stub mechanism (Decision: `MAKE` override)"_
    - Gate: `MAKE=true bash install.sh` -> last line `INSTALL: done`, exit 0
      (coreutils `true` stands in for `make` as the stub so every step "succeeds",
      proving the happy-path order and the begin/done messages without running a
      real step).
    - Commit: `feat(m9): install.sh step orchestrator`

  - [ ] 1.2 Write `tests/integration/install-cases.sh` (the Install_Smoke_Test)
    - Create the case-based smoke test exactly as the design's
      "`tests/integration/install-cases.sh`" section specifies, modelled on
      `tests/integration/bootstrap-cases.sh`: a temp work dir with
      `trap 'rm -rf "$WORK"' EXIT`, a `make` stub selected via `MAKE=<stub>` that
      appends each target it is called with to `$STATE_DIR/targets.log` (one target
      per line, in call order) and exits with `${STUB_FAIL_STATUS:-1}` when the
      target equals `${STUB_FAIL:-}` and 0 otherwise, and a
      `new_case`/`env_run`/`expect_*`/`show_on_failure` harness with an
      `expect_targets` helper comparing `targets.log` to an expected sequence.
      Implement the six cases from the design's table: all-succeed order (exit 0,
      `targets.log` is exactly `bootstrap`, `download`, `convert`, `build/cobotron`,
      a begin line per step, final `INSTALL: done`); bootstrap/download/convert/
      build-cobotron each failing in turn via `STUB_FAIL=<target>` (exit non-zero,
      `targets.log` stops at the failing target with no later step, stderr carries
      `INSTALL: <step> failed`); and the token-leak guard (sentinel `HF_TOKEN` and a
      sentinel `.hf_token`, combined stdout+stderr never contains either sentinel,
      exit 0). The token-leak case must leave **no** stray `.hf_token` in the repo
      root — write it under the temp dir (or remove it on cleanup) so the working
      tree stays clean. The run loads no model and runs no real apt/download/
      convert/compile, so it finishes well under a minute. Final output
      `INSTALL-SMOKE: <N> cases, <M> failures` then, if `M` is 0,
      `INSTALL-SMOKE TESTS: all passed` (exit 0), else `INSTALL-SMOKE TESTS: FAILED`
      (exit non-zero).
    - _Requirements: 10.1, 10.2, 10.3, 10.4, 10.5, 10.6, 10.7, 3.3_
    - _Design: "Components and Interfaces → `tests/integration/install-cases.sh`"; "Correctness Properties 1, 2, 3"; "Testing Strategy → Install smoke test"_
    - Gate: `bash tests/integration/install-cases.sh` -> last line `INSTALL-SMOKE TESTS: all passed`, exit 0
    - Commit: `test(m9): stubbed install.sh smoke test`

- [ ] 2. Wire into the suite and write the README

  - [ ] 2.1 Wire the smoke test into the M1 suite
    - Add the one new row to the here-doc `TESTS` table in `scripts/run-tests.sh`,
      immediately after the existing `repo-hygiene` row, exactly:
      `install-smoke|tests/integration/install-cases.sh|INSTALL-SMOKE TESTS: all passed`.
      This is the **only** change to `scripts/run-tests.sh` (Decision B): the
      preconditions, the loop, the fixtures-unchanged check, and the
      `M1 TESTS: all passed` / `M1 TESTS: FAILED` endings are untouched, so neither
      the M1 suite's final line nor `make test`'s final `M5 TESTS: all passed`
      changes. Optionally add a `.PHONY` convenience target `test-install-smoke` to
      the Makefile that runs `@bash tests/integration/install-cases.sh`, mirroring
      the `test-m8b-*` wrappers — this convenience target is **optional** and does
      **not** participate in the `make test` final-line chain. This task edits the
      M1-suite file, so its gate runs the M1 suite.
    - _Requirements: 11.3, 9.3_
    - _Design: "Hooking the smoke test into `make test` (Decision B)"; "Components and Interfaces → `scripts/run-tests.sh` (edit)"_
    - Gate: `make test-m1` -> last line `M1 TESTS: all passed`, exit 0
      (runs the M1 suite with the new row; this task changed the M1-suite file, so
      running the full M1 suite is the warranted gate per the project's "run a
      suite only when the task changed its files" rule).
    - Commit: `test(m9): run the install smoke test in the M1 suite`

  - [ ] 2.2 Write `README.md` and run the clean-clone milestone gate
    - Replace the single-line `README.md` with the full README following the
      design's "`README.md`" section layout: what COBOTRON is — a local inference
      runtime for Llama 3.2 1B Instruct written in GnuCOBOL, with the only C being
      OpenBLAS and glibc called straight from COBOL and those calls living only in
      `cobol/blas.cob` and `cobol/platform.cob`; the requirements — target platform
      Ubuntu 24.04 and the six packages `gnucobol3`, `libopenblas-dev`,
      `python3.12`, `python3.12-venv`, `gcc`, `make`; install via `./install.sh`
      (one sentence that it orchestrates the four make steps in order and stops on
      the first failure); model download — the default ungated `make download`
      against the `unsloth/Llama-3.2-1B-Instruct` mirror needing no license and no
      token, the optional Token_Mechanism (`HF_TOKEN` env var or a `.hf_token` file
      at the repo root, only for a hypothetical gated primary source, not needed
      for the default path), and the Manual_Download_Fallback listing the six
      checkpoint files `config.json`, `generation_config.json`, `model.safetensors`,
      `tokenizer.json`, `tokenizer_config.json`, `special_tokens_map.json` into
      `models/Llama-3.2-1B-Instruct/` then re-running `make download` or
      `make convert` so the SHA-256 check still runs; convert with `make convert`;
      build with `make build/cobotron`; run the terminal interface with
      `scripts/cobotron-tui.sh`; known limits — the eight-row block logo is about
      109 columns wide and wraps or does not fit on a terminal narrower than that,
      including an 80-column screen, so a wide terminal is recommended, and COBOL
      float arithmetic is slow (see `docs/benchmarks.md` for the measured numbers);
      a one-line Development note that `make test` runs the M1–M5 suites and
      `make lint` (`ruff check` + `ruff format --check` over `tools/` and
      `tests/python/`) runs as part of the M1 suite; and the MIT License as stated
      in the repository `LICENSE` file. Then run the clean-clone milestone gate.
      The gate below is **both** this task's gate and the M9 milestone gate
      (roadmap: `make test` green from a fresh clone).
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 6.1, 6.2, 6.3, 6.4, 7.1, 7.2, 7.3, 7.4, 8.1, 8.2, 9.4, 11.1, 11.2_
    - _Design: "Components and Interfaces → `README.md`"; "Testing Strategy → Milestone gate (`make test`)"_
    - Gate: `make test` -> last line `M5 TESTS: all passed`, exit 0
      (the clean-clone milestone gate: the whole suite, including the new
      install-smoke row and `make lint`, green).
    - Commit: `docs(m9): project README`

  - [ ] 2.3 Add the opt-in `test-install` live end-to-end target
    - Add a `.PHONY` Makefile target `test-install` (with a `##` help description,
      and add its name to the Makefile `.PHONY` list) exactly as the design's
      "`test-install` (Makefile target, opt-in)" section specifies: it runs the
      **real** `./install.sh` end to end — no stub, no `MAKE` override — so
      `make bootstrap`, `make download`, `make convert`, `make build/cobotron` all
      run for real. After `./install.sh` returns: a non-zero `install.sh` exit
      fails the target (print `INSTALL-LIVE TESTS: FAILED (...)`, exit non-zero);
      on a zero exit, verify `build/cobotron` exists and is executable with
      `[ -x build/cobotron ]`, failing non-zero if it is absent or not executable;
      on full success print `INSTALL-LIVE TESTS: all passed` and exit 0. The recipe
      checks each status explicitly (no reliance on recipe-wide `set -e`),
      consistent with the existing aggregate `test-m*` recipes. It is **opt-in** and
      **not** added to the `make test` chain — `make test` stays `test-m1` through
      `test-m5`, ends `M5 TESTS: all passed`, and stays offline; `test-install` is
      the only test allowed network access and real time. Honest grounding (one
      line): with the six packages already installed and non-tty recipe stdin,
      `make bootstrap` reports them present and does not prompt for sudo;
      `make download` prints `DOWNLOAD: checkpoint present, skipped` when the model
      is present (the full ~2.5 GB fetch happens only on a clean machine);
      `make convert` always runs the converter (~a minute). It reimplements none of
      the download/verify/redaction logic already unit-tested in `tools/download.py`.
    - _Requirements: 12.1, 12.2, 12.3, 12.4, 12.5, 12.6, 12.7, 12.8, 12.9, 12.10_
    - _Design: "Components and Interfaces → `test-install` (Makefile target, opt-in)"; "Testing Strategy → Live end-to-end install (`make test-install`)"_
    - Gate: `make test-install` -> last line `INSTALL-LIVE TESTS: all passed`, exit 0
      (runs the real install end to end; on a dev machine with the model present it
      skips the download fetch and takes about a minute for the always-run
      converter).
    - Commit: `test(m9): live end-to-end install acceptance target`

## Notes

- Project convention (steering) over the generic workflow: tests are mandatory
  gates, not optional, so no sub-task is marked optional (`*`) — this matches the
  committed M1–M8d `tasks.md`. The single exception noted in the task text is the
  `test-install-smoke` Makefile convenience target inside task 2.1, which is
  optional because it does not participate in the `make test` final-line chain.
- `install.sh` is a pure orchestrator: it only observes each step's exit status,
  never its internals, so the download lock verification and token redaction
  (`tools/download.py`), the `CONVERT: missing …` stop and SHA-256 output
  (`scripts/convert.sh`), and the package detection (`scripts/bootstrap.sh`) stay
  owned and tested where they live and are not re-run or re-tested in M9.
- The smoke test is the fast gate (a handful of four-iteration loops against a
  trivial stub, well under a minute); the clean-clone `make test` is the milestone
  gate and the slow one, run only at task 2.2.
- The tasks are strictly linear because each gate needs the previous task's file:
  1.2 drives the `install.sh` from 1.1, 2.1 runs the smoke test from 1.2, and
  2.2's `make test` needs the wired row and every deliverable in place.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["2.1"] },
    { "id": 3, "tasks": ["2.2"] },
    { "id": 4, "tasks": ["2.3"] }
  ]
}
```
