# Implementation Plan: M4 Tokenizer and Chat Template

## Overview

The plan follows the pipeline order of the design, earliest stage first so later stages inherit working code: the Makefile wiring and the two generated fixture copybooks, the additive Python reader layer and the Broken_File_Generator the COBOL refusal test consumes, then `TOKENIZER-INIT` (map plus the nine Validation_Checks, the not-init guard, `TK-UNLOAD`) with the broken-file refusal, then `TOKENIZER-ENCODE` built up stage by stage in the encoder's own order (strict UTF-8 decode, class/contraction membership, the Merge_Table and Sorted_Index searches, the hand-written seven-alternative pretokenizer, byte-level BPE and the never-emit-special guarantee, then the parity/sweep/alt-probe breadth), then `TOKENIZER-DECODE` with its byte-exact round trip, then `TOKENIZER-CHAT` with the budget check, the COBOL `test-tokenizer` driver that runs encode/round-trip/acceptance over the fixtures, the Python acceptance check, the M4 checkpoint and the milestone gate with its commit. Languages are those of the design: GnuCOBOL free format for `cobol/` and `tests/cobol/`, Python 3.12 for `tools/` and `tests/python/`, and GNU make. No C source is written anywhere; the M2 FFI_Audit still enforces that, and every operating-system call stays inside `cobol/platform.cob`.

Conventions for every task:

- Every leaf task ends with a gate: "Gate: `<command>` → last line `<line>`", run from the repository root, exit status 0. The task is done only after the gate has been run and its last lines and exit code shown to the user. A clean compile is never a gate; the gate runs the actual test.
- Commands run from the repository root. Python gates use `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python …`, which is what the Makefile exports; property drivers add `COBOTRON_PBT=fast`. COBOL tests build to `build/test-<name>` and print `<NAME> TESTS: all passed` on success.
- Per the workflow steering: after a task, run only that task's own test. The full runs — the full fixture parity, the full random sweep, the full alternative-probe set, the full property profiles, the `tokenizer.json` SHA-256 acceptance check and the re-run of the M1–M3 suites — run only at the checkpoint task and the final gate, never per task.
- Per-task tests use the smallest input that proves the point: the UTF-8/membership/merge harness probes need no model run, the pretokenizer and parity per-task runs use the fast profile and the 24 committed fixture cases, the refusal test uses the kilobyte-to-few-megabyte defect copies, and a per-task test stays well under a minute.
- Property tests have two profiles via `COBOTRON_PBT` (fast ≈ 50 examples, full ≈ 100+ plus the documented fixed cases), from the shared `tests/python/harness.py`. The per-task gate runs `COBOTRON_PBT=fast`; the checkpoint and the final gate run `COBOTRON_PBT=full`.
- COBOL builds are sequential: never two `make`/`cobc` runs at once (that broke M3). The waves below never place two COBOL-building tasks together; only Python-only tasks share a wave. Make rules depend only on their real inputs, so a changed `.cob` (or a copybook it `COPY`s) recompiles only that program and relinks only the binaries that include it; a second run with nothing changed does zero work.
- The Reference_Tokenizer (`tokenizers` 0.21.0 from the checkpoint `tokenizer.json`) is authoritative. When COBOL ids disagree with it, the reference is right until proven otherwise; no fixture, expected id list or probe is ever altered to make a test pass — the COBOL encoder is fixed instead.
- Any task that writes COBOL lists, in its result notes, each non-obvious COBOL feature it used, one sentence each, because the maintainer does not read COBOL.

## Tasks

- [ ] 1. Makefile wiring and the generated fixture copybooks
  - [ ] 1.1 Add the M4 variables, file rules and phony targets to the Makefile
    - Add `TOK_SOURCES := cobol/tokenizer-init.cob cobol/tokenizer-encode.cob cobol/tokenizer-decode.cob cobol/tokenizer-chat.cob cobol/platform.cob` and `TOK_COPY := cobol/copy/tokenizer.cpy`, reusing the project `COBFLAGS := -x -free -fstatic-call -I cobol/copy` with no C input (R15.1)
    - File rules `cobol/copy/tokenizer-fixture.cpy: tests/fixtures/tokenizer-cases.json tools/gen_tokenizer_fixture_cpy.py` and `cobol/copy/acceptance-ids.cpy: tests/fixtures/acceptance.json tools/gen_acceptance_ids_cpy.py`, each running `$(PY) -m tools.gen_…`, so a generated copybook rebuilds only when its JSON or generator changes
    - File rules `build/test-tokenizer`, `build/tok-cli`, `build/tokenizer-harness`, each listing `$(TOK_SOURCES)` and `$(TOK_COPY)` (and the two generated copybooks for `build/test-tokenizer`) plus its own driver as prerequisites, compiling with `$(COBC) $(COBFLAGS)` to a temp name renamed only on success so a `cobc` failure leaves no stale binary (R15.2, R15.4)
    - Phony `test-tokenizer` (the per-task gate) builds and runs `build/test-tokenizer` and the fast profile of the per-task property drivers, under a minute, running neither the full sweep nor the SHA-256 acceptance (R15.6, R15.7)
    - Phony `test-m4` (the M4 aggregate and checkpoint) builds the three binaries, then runs the Tokenizer_Test, the full-profile Parity_Test, Sweep_Test, Alternative_Probe_Test, the remaining full-profile property drivers, the broken-file refusal test and the Python acceptance test, naming any failing suite and printing `M4 TESTS: all passed` only when every M4 suite exited 0 (R15.5, R15.8)
    - Redefine phony `test` to run `test-m1`, then `test-m2`, then `test-m3`, then `test-m4`, exiting 0 only if all four did, so `make test`'s final printed line is `M4 TESTS: all passed` and the earlier milestones stay in the gate (R15.8)
    - `## description` help lines (≤ 80 chars) for `test-tokenizer`, `test-m4`
    - _Requirements: 15.1, 15.2, 15.3, 15.4, 15.5, 15.6, 15.7, 15.8_
    - Gate: `make help` → the listing includes `test-tokenizer`, `test-m4` and `test`; exit 0

  - [ ] 1.2 Write `tools/gen_tokenizer_fixture_cpy.py`, generate `cobol/copy/tokenizer-fixture.cpy`, and its drift test
    - `gen_tokenizer_fixture_cpy.py` reads `tests/fixtures/tokenizer-cases.json` and writes the 24 cases: each as its own `05 FILLER` group holding the case text as an exact `PIC X` hex literal with its byte length, the expected id count and ids, and a has-special-literal flag, followed by a `REDEFINES` of the block as `TK-FX-CASE OCCURS 24`, so the table is both initialised and subscriptable (the M3 `canonical-order.cpy` idiom)
    - `make cobol/copy/tokenizer-fixture.cpy` produces the committed copybook; `tests/python/test_tokenizer_fixture_cpy.py` asserts the committed file is byte-identical to a fresh generation so the COBOL table can never silently diverge from the fixture
    - _Requirements: 11.1, 12.1, 12.2_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_fixture_cpy.py` → last line `TOKENIZER-FIXTURE TESTS: all passed`, exit 0

  - [ ] 1.3 Write `tools/gen_acceptance_ids_cpy.py`, generate `cobol/copy/acceptance-ids.cpy`, and its drift test
    - `gen_acceptance_ids_cpy.py` reads `tests/fixtures/acceptance.json` and writes the acceptance question text (`"What is the capital of Poland?"`) as a `PIC X` hex literal with its byte length and the 42 `prompt_ids` as a `TK-ACC-ID OCCURS 42` table
    - `make cobol/copy/acceptance-ids.cpy` produces the committed copybook; `tests/python/test_acceptance_ids_cpy.py` asserts the committed file is byte-identical to a fresh generation and that the id count is 42
    - _Requirements: 9.3, 13.1, 13.3_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_acceptance_ids_cpy.py` → last line `ACCEPTANCE-IDS TESTS: all passed`, exit 0

- [ ] 2. Additive Python reader layer for the two COBOL-added checks
  - [ ] 2.1 Add `COBOL_EXTRA_CHECKS` / `verify_cobol_checks` to `tools/tokenizer_format.py` without touching the frozen M1 contract
    - Leave `open_tokenizer`, the `READER_CHECKS` tuple (the seven M1 checks), `_check`, and the doc's M1 "Tokenizer_Reader check order" block byte-for-byte unchanged, so `tests/python/test_format_docs.py` and `tests/python/test_tokenizer_reader.py` Property 15 are untouched and M1 stays green by construction
    - Add `COBOL_EXTRA_CHECKS = ("sorted_index_order", "class_tables")` and `verify_cobol_checks(data)` that runs the two additional checks on an already-parsed, already-valid file — `sorted_index_order` (every adjacent Sorted_Index pair strictly increasing under the unsigned shorter-first byte-wise rule) and `class_tables` (each of the eleven class/contraction sections present and each range `start` ≤ `end` with `start` > previous `end` + 1) — raising the same `TokenizerFormatError` type with the new check names; widen that error's allowed-name validation to accept the two new names without altering `READER_CHECKS`
    - Document the two new checks in a new M4 subsection of `docs/tokenizer-format.md`, not inside the M1 check-order block that `test_format_docs.py` pins (documentation updated in the task that adds the behaviour)
    - Add `tests/python/test_tokenizer_cobol_checks.py`: `verify_cobol_checks` passes the committed valid file and raises `TokenizerFormatError` naming `sorted_index_order` on a swapped adjacent pair and `class_tables` on a start-exceeds-end range
    - Because this touches a shared M1 file, the gate must re-run `make test-m1` and confirm `M1 TESTS: all passed` (exit 0) after the new unit test passes
    - _Requirements: 3.1, 3.2, 3.3, 3.4, 14.3_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_tokenizer_cobol_checks.py && make test-m1` → last line `M1 TESTS: all passed`, exit 0

- [ ] 3. Broken_File_Generator
  - [ ] 3.1 Write `tools/break_tokenizer.py`
    - Derive ten defect files under `build/broken-tok/` from a valid Tokenizer_File input (default `models/cobotron/tokenizer.bin`): one per check `magic`, `format_version`, `header_size`, `file_size`, `section_bounds`, `section_overlap`, `entry_counts`, `sorted_index_order`, `class_tables`, plus one `truncated` file cut below the 512-byte header, each differing by exactly one defect that violates its target's precondition while leaving every earlier check in the fixed order satisfiable (R14.1, R14.2)
    - Refuse a missing/unreadable/invalid input (checked with `open_tokenizer` then `verify_cobol_checks`): write no files, leave existing `build/` outputs unchanged, exit non-zero naming the unmet precondition; the committed `models/` file is never modified or overwritten (R14.5)
    - After writing each file, self-confirm through the additive path — `open_tokenizer` for a defect targeting one of the seven frozen checks, `verify_cobol_checks` for a `sorted_index_order`/`class_tables` defect — and assert the raised `TokenizerFormatError.check` equals the intended target (for `truncated`, the first check whose bytes fall past the file length), erroring out if any file fails to fail as intended (R14.3); no randomness, so two runs produce byte-identical files (R14.6)
    - _Requirements: 14.1, 14.2, 14.3, 14.5, 14.6_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.break_tokenizer` → last line `BREAK-TOKENIZER: 10 self-confirmed defect files in build/broken-tok`, exit 0

  - [ ] 3.2 Write the generator property test in `tests/python/test_break_tokenizer.py`
    - Over the ten defect targets and two consecutive runs from the same valid input: each written file is rejected by the Tokenizer_Reader naming exactly its target check (for `truncated`, the first check whose bytes fall past the file length), and the two runs produce byte-identical output files with identical names
    - **Property 8: The Broken_File_Generator is deterministic and self-confirming**
    - **Validates: Requirements 14.1, 14.3, 14.6**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_break_tokenizer.py` → last line `BREAK-TOKENIZER TESTS: all passed`, exit 0

- [ ] 4. Tokenizer_Init, the shared copybook, and the parity CLI skeleton
  - [ ] 4.1 Write `cobol/copy/tokenizer.cpy`, `cobol/tokenizer-init.cob`, guarded stub entries for the other three programs, and `tests/cobol/tok-cli.cob`
    - `cobol/copy/tokenizer.cpy`: the `78` Result_Code constants (`TK-OK` 0 … `TK-ERR-BUDGET` 9) and buffer bounds (`TK-MAX-INPUT-BYTES` 1048576, `TK-PIECE-MAX` 65536, `TK-TOKEN-CAP` 128); the `01 TK-SHARED EXTERNAL` record (loaded flag, mapping pointer and length, the header scalars and the 18 section offsets with the 11 class/contraction lengths); the `LINKAGE SECTION` overlays `TK-HEADER`, `TK-ID-TABLE`, `TK-SORTED-INDEX`, `TK-BYTE-TABLE`, `TK-MERGE-TABLE`, `TK-SPECIAL-TABLE`, `TK-TOKEN`, `TK-CLASS-SECTION` at the exact `docs/tokenizer-format.md` offsets using native usages; and the caller-side records (`TK-PATH-PTR`, `TK-DIAG`, the encode/decode/chat argument records)
    - `cobol/tokenizer-init.cob` (program-id `TOKENIZER-INIT`, prefix `TK-`): `TK-LOAD` releases any prior mapping, `CALL "PF-MAP-FILE"` with the full byte length (failure → `TK-ERR-IO`, no check run, flag "N"), then runs the nine Validation_Checks in the fixed order, each bounding its byte range against `TK-MAP-LEN` first so a truncated file fails the first check whose bytes fall past the mapping; the first failure sets `TK-ERR-FORMAT`, records `TK-DIAG-CHECK` (plus `TK-DIAG-SECTION`/`TK-DIAG-INDEX` for `class_tables`/`sorted_index_order`) and runs no later check; on all nine passing it copies the header scalars and section offsets into `TK-SHARED`, sets the flag "Y" and `TK-OK`. `TK-UNLOAD` calls `PF-UNMAP-FILE` with the recorded pointer/length (nothing mapped → `TK-ERR-NOT-INIT`, no call). All reads go through `SET ADDRESS OF` over the mapping; no section is copied into `WORKING-STORAGE` (R1.1–1.6, R2.1–2.9, R3.1–3.5)
    - Guarded skeleton entries `TK-ENCODE`, `TK-DECODE`, `TK-CHAT` in `cobol/tokenizer-encode.cob`, `-decode.cob`, `-chat.cob`: each checks `TK-LOADED-FLAG` and returns `TK-ERR-NOT-INIT` when not loaded (the real R1.6 guard), otherwise returns an empty result for now, so the run unit links while the bodies are filled in by later tasks
    - `tests/cobol/tok-cli.cob` → `build/tok-cli`: the file-based CLI with `check <tokenizer.bin>` fully working (`TK-LOAD` only, print `OK` on success or `FORMAT <check>` / `IO` and exit non-zero) and `encode`/`decode`/`chat` subcommands wired to the entries (their output follows the stubs until the bodies land); it `TK-UNLOAD`s before exit and `MOVE 0 TO RETURN-CODE` before a successful `STOP RUN`. It CALLs only `TOKENIZER-*` and `PF-` entries, so the FFI_Audit still passes
    - _Requirements: 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9, 3.1, 3.2, 3.3, 3.4, 3.5, 15.1_
    - COBOL notes to record: an `EXTERNAL` record is one storage instance shared by every separately-compiled program in the run unit that describes it identically — the COBOL shared global, how init "passes" the mapping to the others; `78` is a compile-time named constant with no storage; native usages (`BINARY-LONG`/`BINARY-DOUBLE UNSIGNED`/`PIC X(n)`) read the little-endian file fields directly whereas `PIC 9 COMP` would byte-swap them; `OCCURS … DEPENDING ON` over mapped bytes only bounds subscript checking and allocates nothing; a byte-string compare uses reference modification `ITEM(1:n)` over `min` length and then compares lengths, never comparing two different-length `PIC X` items directly (COBOL space-pads the shorter); every `ENTRY` ends with `GOBACK` and all helper paragraphs follow the entries, the ordering whose violation crashed `PF-MAP-FILE` in M2; the mmap length is passed `BY VALUE SIZE 8` because it exceeds a 32-bit range
    - Gate: `make build/tok-cli && build/tok-cli check models/cobotron/tokenizer.bin` → last line `OK`, exit 0

  - [ ] 4.2 Write the broken-file refusal property test in `tests/python/test_tokenizer_refuse.py`
    - Run `tools/break_tokenizer.py`, then for each of the ten defect files call `build/tok-cli check` and assert it prints `FORMAT <check>` naming the first failing Validation_Check (for `truncated`, the first check whose bytes fall past the mapped length) and exits non-zero, confirming COBOL names the same check the reader named and leaves the tokenizer not loaded; then delete the generated files from `build/broken-tok/` and assert `models/cobotron/tokenizer.bin` is unchanged (R14.4, R14.5)
    - **Property 7: The loader refuses any single-defect file and names the failing check**
    - **Validates: Requirements 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 3.1, 3.2, 3.3, 3.4, 14.2, 14.4**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_refuse.py` → last line `TOKENIZER-REFUSE TESTS: all passed`, exit 0

- [ ] 5. Encode building blocks: strict UTF-8, class membership, and the table searches
  - [ ] 5.1 Implement strict UTF8_Decode in `cobol/tokenizer-encode.cob` and the harness `utf8` probe
    - Implement the UTF8_Decode step: walk the input bytes left to right, decode each code point by the strict rules, and reject an overlong encoding, a code point in U+D800…U+DFFF or above U+10FFFF, and a truncated or out-of-range continuation, setting `TK-ERR-BAD-UTF8` with the offending byte offset and no ids; on success leave the code points in a working array in input order, each decoded exactly once (R4.1, R4.5)
    - Add `tests/cobol/tokenizer-harness.cob` → `build/tokenizer-harness` with a `utf8` mode that reads byte strings from an input file and writes, per string, `TK-OK` plus the decoded code points or `TK-ERR-BAD-UTF8` plus the offset; it CALLs only `TOKENIZER-*`/`PF-` entries so the FFI_Audit passes
    - _Requirements: 4.1, 4.5_
    - COBOL notes to record: a byte is read as `FUNCTION ORD(ch) - 1` to get 0…255; UTF-8 lead/continuation bit tests use arithmetic (`DIVIDE`/`FUNCTION MOD`) because GnuCOBOL has no portable bitwise operators, and the continuation value is assembled by `COMPUTE cp = cp * 64 + (byte - 128)`
    - Gate (shared with 5.2)

  - [ ] 5.2 Write the strict-UTF-8 property test in `tests/python/test_tokenizer_utf8.py`
    - Drive `build/tokenizer-harness` with the minimal encodings of random Unicode scalar sequences (accepted and decoded to exactly those code points in order) and with overlong, surrogate, over-range, truncated and bad-continuation byte strings (rejected with `TK-ERR-BAD-UTF8` and the offending byte offset, no ids)
    - **Property 4: UTF-8 decoding is strict and reports the offending offset**
    - **Validates: Requirements 4.1, 4.2, 4.3, 4.4, 4.5**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_utf8.py` → last line `TOKENIZER-UTF8 TESTS: all passed`, exit 0

  - [ ] 5.3 Implement class and contraction membership and the harness `membership` probe
    - Implement `TK-IS-LETTER`, `TK-IS-NUMBER`, `TK-IS-SPACE` (binary-search the matching class section for the last range whose `start` ≤ cp; member when that range exists and cp ≤ its `end`; `\S` and the negated bracket classes are the complements) and `TK-IN-CONTR(letter, cp)` over the relevant `contraction_*` section so case folding, including U+017F for `s`, matches the reference engine (R5.2, R5.3)
    - Add a `membership` mode to `build/tokenizer-harness` that, per code point, writes the three class results and the eight contraction results
    - _Requirements: 5.2, 5.3_
    - COBOL notes to record: a binary-search midpoint is `COMPUTE MID = (LO + HI) / 2` into an integer, which COBOL truncates without `ROUNDED`
    - Gate (shared with 5.4)

  - [ ] 5.4 Write the class/contraction membership property test in `tests/python/test_tokenizer_classes.py`
    - Drive `build/tokenizer-harness` over random and range-boundary code points across 0…0x10FFFF; assert the COBOL binary-search membership in `class_letter`, `class_number`, `class_whitespace` and each of the eight `contraction_*` tables equals a direct linear scan of that section's ranges read from the file
    - **Property 5: Class and contraction membership equals the file tables**
    - **Validates: Requirements 5.2, 5.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_classes.py` → last line `TOKENIZER-CLASSES TESTS: all passed`, exit 0

  - [ ] 5.5 Implement the Merge_Table and Sorted_Index binary searches and the harness `merge` probe
    - Implement the Merge_Table search by `(left, right)` (compare `left` first, `right` only when lefts are equal, returning rank and result when present and an absent verdict otherwise) and the Sorted_Index whole-piece search (compare the common prefix byte by byte as unsigned values, then compare lengths so a shorter string sorts before a longer one sharing its prefix); the Sorted_Index is never consulted to choose a merge (R6.5, R6.6)
    - Add a `merge` mode to `build/tokenizer-harness` that, per `(left, right)` pair, writes the rank and result or an absent marker
    - _Requirements: 6.5, 6.6_
    - COBOL notes to record: the pair comparison orders on `TK-M-LEFT` then `TK-M-RIGHT` as two `BINARY-LONG` values; the Sorted_Index comparison reuses the `min`-length reference-modification rule from 4.1 so it never space-pads a short token against its prefix
    - Gate (shared with 5.6)

  - [ ] 5.6 Write the merge-lookup property test in `tests/python/test_tokenizer_merges.py`
    - Drive `build/tokenizer-harness` over random id pairs including present pairs and near-miss neighbours; assert the rank and result the COBOL Merge_Table binary search returns, or its absent verdict, equal a linear scan of the Merge_Table for the same pair
    - **Property 6: The Merge_Table binary search equals a linear scan**
    - **Validates: Requirements 6.3, 6.5**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_merges.py` → last line `TOKENIZER-MERGES TESTS: all passed`, exit 0

- [ ] 6. Pretokenizer, byte-level BPE, and encoder parity
  - [ ] 6.1 Implement the hand-written pretokenizer `TK-NEXT-PRETOKEN` and its boundary test
    - Implement the scanner that, at each position, tries the seven Pretokenizer_Regex alternatives in the fixed order 1→7 and takes the first that matches ≥ 1 code point, using the 5.3 membership routines and literal code-point compares for CR (U+000D), LF (U+000A), space (U+0020) and apostrophe (U+0027), with no regex engine: alt 1 `(?i:'s|'t|'re|'ve|'m|'ll|'d)` via the contraction tables; alt 2 `[^\r\n\p{L}\p{N}]?\p{L}+`; alt 3 `\p{N}{1,3}` (never a fourth number); alt 4 ` ?[^\s\p{L}\p{N}]+[\r\n]*`; **alt 5 `\s*[\r\n]+` tried before alts 6 and 7** so a whitespace run ending in CR/LF is taken here; **alt 6 `\s+(?!\S)` with the verified give-back** (when a non-whitespace code point follows the run, leave the final whitespace code point unconsumed to attach to the next pretoken; at end of input consume the whole run); alt 7 `\s+` for a remaining whitespace run; every input code point lands in exactly one pretoken (R5.1, R5.4–5.10)
    - Expose the pretoken byte boundaries through a `pretokens` mode in `build/tok-cli` (or `build/tokenizer-harness`); write `tests/python/test_tokenizer_pretok.py` that drives it on the 24 fixture cases and the eight pinned whitespace strings (`"a  \n  b"`, `"hello\r\nworld"`, `"   a"`, `"a   b"`, `"a   "`, `"word    "`, and two contraction/letter probes) and asserts the boundaries equal each case's `pretokens_hex` and the Reference_Tokenizer's pre-tokenization (R5.7, R5.8, R5.10)
    - _Requirements: 5.1, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10_
    - COBOL notes to record: the alternatives are plain paragraph logic over the code-point working array with literal numeric compares for CR/LF/space/apostrophe — there is no regex engine anywhere in the program
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_pretok.py` → last line `TOKENIZER-PRETOK TESTS: all passed`, exit 0

  - [ ] 6.2 Implement `TK-BPE-PIECE` and wire the full `TK-ENCODE`
    - `TK-BPE-PIECE`: when `TK-IGNORE-MERGES` is 1, binary-search the Sorted_Index for the whole pretoken byte string and, if a Regular_Token has exactly those bytes, emit that one id with no merge step (R6.1); otherwise start one single-byte token per byte from the Byte_Table (R6.2), then repeatedly choose among adjacent pairs present in the Merge_Table the one with the lowest rank (leftmost on a tie), replace it with that entry's `result` (R6.3), and stop when no adjacent pair is present, emitting the remaining ids in order (R6.4); the pieces' working arrays are sized to `TK-PIECE-MAX`, a pretoken over that bound returning `TK-ERR-PIECE-TOO-LONG`
    - Wire `TK-ENCODE` end to end: guard not-loaded (`TK-ERR-NOT-INIT`) and oversized/negative length (`TK-ERR-BAD-ARG`), UTF8_Decode, pretokenize, BPE each pretoken, append ids, and return `TK-ERR-OUTPUT-SMALL` with the required count when the id count exceeds the caller capacity, else set `TK-ENC-COUNT` and `TK-OK`; every emitted id is a Regular_Token id 0…127999, so a special-token literal in the input encodes as its byte ids and never a special id (R6.7, R6.8, R7.1, R7.2, R7.3); wire the `encode` subcommand of `build/tok-cli` to this entry, writing ids as little-endian `int32`
    - _Requirements: 6.1, 6.2, 6.3, 6.4, 6.7, 6.8, 7.1, 7.2, 7.3_
    - COBOL notes to record: the BPE id sequence and the pair-scan use fixed `OCCURS TK-PIECE-MAX` working tables that shrink as pairs merge, so no storage is allocated per pretoken; the merge choice is the Merge_Table rank rule from 5.5, not any lowest-id shortcut
    - Gate (shared with 6.3)

  - [ ] 6.3 Write the fixture Parity_Test in `tests/python/test_tokenizer_parity.py`
    - Encode every case of the Tokenizer_Cases_Fixture with `build/tok-cli encode` and with the Reference_Tokenizer (`tokenizers` 0.21.0 from the checkpoint `tokenizer.json`, special-token splitting disabled) and pass only when the two id lists are equal id for id and in order for every case, reporting the input, expected ids and COBOL ids on a mismatch without adjusting the expected ids
    - **Property 1: The COBOL encoder matches the Reference_Tokenizer**
    - **Validates: Requirements 5.1, 5.4, 5.5, 5.6, 5.7, 5.8, 5.9, 5.10, 6.1, 6.2, 6.3, 6.4, 6.6, 6.7, 6.8, 7.2, 7.3, 11.1, 11.6, 11.7**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_parity.py` → last line `TOKENIZER-PARITY TESTS: all passed`, exit 0

  - [ ] 6.4 Write the no-special-id property test in `tests/python/test_tokenizer_nospecial.py`
    - Drive `build/tok-cli encode` over random strings including Special_Token literals such as `<|eot_id|>` and `<|begin_of_text|>`; assert every emitted id lies in 0…127999 and none in 128000…128255, and that a literal encodes to the same ids the reference produces with special splitting disabled
    - **Property 3: Encoding text never emits a Special_Token id**
    - **Validates: Requirements 7.1, 7.2, 7.3**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_nospecial.py` → last line `TOKENIZER-NOSPECIAL TESTS: all passed`, exit 0

  - [ ] 6.5 Write the Alternative_Probe_Test in `tests/python/test_tokenizer_altprobe.py`
    - Encode at least one dedicated probe per Pretokenizer_Regex alternative with `build/tok-cli encode` and the Reference_Tokenizer — `"it's"`/`"They'Ll"` (alt 1), `"(hello"` (alt 2), `"12"`/`"2024"` (alt 3), `"!!!"`/`" ..."` (alt 4), `"a  \n  b"`/`"hello\r\nworld"` (alt 5), `"   a"`/`"a   b"` (alt 6), `"a   "`/`"word    "` (alt 7) — and report which alternative's probe diverged when the id lists differ, so a sweep divergence can be localised
    - _Requirements: 11.5, 11.6_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_altprobe.py` → last line `TOKENIZER-ALTPROBE TESTS: all passed`, exit 0

  - [ ] 6.6 Write the random Sweep_Test in `tests/python/test_tokenizer_sweep.py`
    - Generate at least three hundred fixed-seed random strings spanning ASCII, multi-byte UTF-8, whitespace, digit runs and punctuation, and explicitly covering mixed-case apostrophe contractions including `'S`, `'Ll` and the long-s `'ſ` (U+017F), CR/LF/CR-LF mixes with whitespace runs longer than four code points, digit runs longer than three, Polish diacritics (`ł`, `ą`, `ż`, `ś`) and multi-byte multi-code-point emoji; encode each with `build/tok-cli encode` and the Reference_Tokenizer and pass only when every id list matches, reporting the input, expected ids and COBOL ids on a mismatch (the per-task gate runs the fast profile; the full ≥300-string sweep runs at the checkpoint and the gate)
    - **Property 1: The COBOL encoder matches the Reference_Tokenizer**
    - **Validates: Requirements 11.2, 11.3, 11.4, 11.6, 11.7**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_sweep.py` → last line `TOKENIZER-SWEEP TESTS: all passed`, exit 0

- [ ] 7. Tokenizer_Decode and the byte-exact round trip
  - [ ] 7.1 Implement `cobol/tokenizer-decode.cob` and wire `tok-cli decode`
    - One entry `TK-DECODE` handles both the single-id and list cases (a single id is a list of count 1): guard not-loaded (`TK-ERR-NOT-INIT`); for each id in order, reject an id outside 0…128255 with `TK-ERR-BAD-ID` and the offending id and no output (R8.3), otherwise append that id's Token_Bytes read through the id table with no separator (R8.1, R8.2), a Special_Token id (128000…128255) yielding its literal UTF-8 text exactly as stored (R8.5); return `TK-ERR-OUTPUT-SMALL` with the required length when the running length exceeds the caller capacity, else set `TK-DEC-LEN` and `TK-OK`; wire the `decode` subcommand of `build/tok-cli` to read `int32` ids and write the raw decoded bytes
    - _Requirements: 8.1, 8.2, 8.3, 8.5_
    - COBOL notes to record: one `ENTRY` serves single id and list because a single id is just count 1; a token's bytes are read as `TK-TOKEN(1:TK-ID-LENGTH)` over the mapping, never copied
    - Gate (shared with 7.2)

  - [ ] 7.2 Write the decode round-trip property test in `tests/python/test_tokenizer_roundtrip.py`
    - For well-formed UTF-8 strings containing no Special_Token literal, drive `build/tok-cli encode` then `decode` and assert the decoded bytes equal the original input bytes; and for single-id and multi-id lists assert the decoded output is the concatenation of each id's stored Token_Bytes in order with no separator
    - **Property 2: Decode is the left inverse of encode, byte for byte**
    - **Validates: Requirements 8.1, 8.2, 8.4, 12.1**
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_roundtrip.py` → last line `TOKENIZER-ROUNDTRIP TESTS: all passed`, exit 0

- [ ] 8. Chat template, the COBOL driver, and the acceptance check
  - [ ] 8.1 Implement `cobol/tokenizer-chat.cob`, wire `tok-cli chat`, and the budget example test
    - `TK-CHAT` assembles the Llama 3.2 Instruct prompt into a working id list: `TK-BOS-ID`; then for the system, user and assistant blocks the `TK-START-HEADER-ID` / role word (`"system"`/`"user"`/`"assistant"`) / `TK-END-HEADER-ID` / body / `TK-EOT-ID` structure, with the system body `"\n\nCutting Knowledge Date: December 2023\nToday Date: 26 Jul 2024\n\n"` and the user body `"\n\n"` + the question, the assistant block opening with `"\n\n"`; every special id is taken only from the file's Special_Token table at the template's own positions, and every text segment (including the question) is routed through `TOKENIZER-ENCODE`, so a special literal in the question becomes Regular_Token ids; the pinned date strings `"December 2023"` and `"26 Jul 2024"` are literals and the host clock is never read (R9.1, R9.2, R9.4, R9.5)
    - Budget then output-size (R10): count the assembled ids; over 2048 → `TK-ERR-BUDGET` with the required count and the budget and no ids (R10.1, R10.2); within budget but over the caller capacity → `TK-ERR-OUTPUT-SMALL` with the required count; else copy the ids, set `TK-CHAT-COUNT` and `TK-OK` (R10.3); wire the `chat` subcommand of `build/tok-cli` to write the id list as `int32`
    - Write `tests/python/test_tokenizer_budget.py`: drive `build/tok-cli chat` with a question long enough to push the assembled prompt past 2048 ids and assert `TK-ERR-BUDGET`, the reported required count and budget 2048, and no ids returned
    - _Requirements: 9.1, 9.2, 9.4, 9.5, 10.1, 10.2, 10.3_
    - COBOL notes to record: the date and role strings are `PIC X` literals in `WORKING-STORAGE`, so no clock or host call occurs; `TK-CHAT` reuses the loaded `TK-SHARED` special ids and calls `TK-ENCODE` for every text run rather than re-implementing encoding
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache COBOTRON_PBT=fast .venv/bin/python tests/python/test_tokenizer_budget.py` → last line `TOKENIZER-BUDGET TESTS: all passed`, exit 0

  - [ ] 8.2 Write `tests/cobol/test-tokenizer.cob` — encode, round trip, special-id decode and the acceptance prompt
    - `TK-LOAD` the committed `tokenizer.bin` once, then use the generated `tokenizer-fixture.cpy` and `acceptance-ids.cpy` (no JSON parsing in COBOL): for each of the 24 fixture cases, encode the text and check the ids equal the fixture ids, and for cases without a special-token literal decode those ids and check the bytes equal the text byte for byte; decode each case's expected ids directly and check they equal the text bytes (R12.1, R12.2, R12.3); decode each of `<|begin_of_text|>`, `<|end_of_text|>`, `<|start_header_id|>`, `<|end_header_id|>`, `<|eot_id|>` and check its literal text (R8.5)
    - Run `TK-CHAT` on the acceptance question `"What is the capital of Poland?"` and compare to the 42 `prompt_ids`, reporting the first differing position with expected and produced id on a mismatch (R13.1, R13.2, R13.3); the COBOL driver does no hashing. Print `TOKENIZER TESTS: all passed` and `STOP RUN` with `MOVE 0 TO RETURN-CODE` only when every case passed (R15.6). Loading the real file plus 24 short encodes and one chat assembly runs in a few seconds, under the per-task minute
    - _Requirements: 8.5, 12.1, 12.2, 12.3, 13.1, 13.2, 13.3, 15.6_
    - COBOL notes to record: `MOVE 0 TO RETURN-CODE` before the passing `STOP RUN` keeps the exit status 0; the fixture copybooks give the case text/ids as `VALUE` tables so no JSON reader is needed in COBOL
    - Gate: `make test-tokenizer` → last line `TOKENIZER TESTS: all passed`, exit 0

  - [ ] 8.3 Write the Python acceptance test in `tests/python/test_acceptance_prompt.py`
    - Compute the SHA-256 of the checkpoint `tokenizer.json` and assert it equals `checkpoint_sha256["tokenizer.json"]` in the Acceptance_Fixture (`6b9e4e7fb171f92fd137b777cc2714bf87d11576700a1dcd7a399e7bbe39537b`) before trusting the acceptance ids, tying the loaded `tokenizer.bin` to the pinned source through the M1 conversion; then drive `build/tok-cli chat` on `"What is the capital of Poland?"` and assert the ids equal the fixture's 42 `prompt_ids` id for id (R13.4, R13.1). COBOL performs no hashing
    - _Requirements: 13.1, 13.4_
    - Gate: `env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python tests/python/test_acceptance_prompt.py` → last line `TOKENIZER-ACCEPTANCE TESTS: all passed`, exit 0

- [ ] 9. Checkpoint: full property profile, full parity/sweep, and the M4 suite
  - Run the property gates of 3.2, 4.2, 5.2, 5.4, 5.6, 6.3, 6.4, 6.6, 7.2 again with `COBOTRON_PBT=full` (100+ examples each, plus the documented fixed cases — all 24 fixture pretokens, the seven alternative probes and all ten defect targets), then `make test-m4` (the Tokenizer_Test, the full-profile Parity_Test, Sweep_Test, Alternative_Probe_Test, the remaining property drivers, the broken-file refusal test and the Python acceptance test with the `tokenizer.json` SHA-256 and the 42 `prompt_ids`), and show their last lines and exit codes.
  - Ensure all tests pass, ask the user if questions arise.

- [ ] 10. Milestone gate and commit
  - [ ] 10.1 Run the M4 milestone gate
    - Run `make test`, which runs `test-m1`, then `test-m2`, then `test-m3`, then `test-m4`, so all four suites are checked at the gate; confirm id-for-id parity on the fixtures and the random sweep, the byte-exact decode round trip, and the acceptance prompt producing the fixture's 42 ids, and show the last lines and exit codes
    - The run exits 0 only if all four suites did, and its last printed line is `M4 TESTS: all passed`; if any stage fails, fix the earliest failing stage first and never alter a fixture, an expected id list or a probe to make a test pass
    - _Requirements: 15.8_
    - Gate: `make test` → last line `M4 TESTS: all passed`, exit 0

  - [ ] 10.2 Commit the milestone
    - `git add` the M4 files by name (`cobol/tokenizer-init.cob`, `cobol/tokenizer-encode.cob`, `cobol/tokenizer-decode.cob`, `cobol/tokenizer-chat.cob`, `cobol/copy/tokenizer.cpy`, `cobol/copy/tokenizer-fixture.cpy`, `cobol/copy/acceptance-ids.cpy`, `tools/break_tokenizer.py`, `tools/gen_tokenizer_fixture_cpy.py`, `tools/gen_acceptance_ids_cpy.py`, `tools/tokenizer_format.py`, `tests/cobol/test-tokenizer.cob`, `tests/cobol/tok-cli.cob`, `tests/cobol/tokenizer-harness.cob`, `tests/python/test_tokenizer_*.py`, `tests/python/test_break_tokenizer.py`, `tests/python/test_acceptance_prompt.py`, `tests/python/test_tokenizer_fixture_cpy.py`, `tests/python/test_acceptance_ids_cpy.py`, `tests/python/test_tokenizer_cobol_checks.py`, `docs/tokenizer-format.md`, `Makefile`); confirm `git diff --cached --name-only | grep -E '^(models|build|\.venv)/'` prints nothing; commit with `feat(m4): COBOL Llama 3 tokenizer, chat template, and reference parity`; do not push
    - _Requirements: 15.8_
    - Gate: `git log -1 --format=%s` → last line `feat(m4): COBOL Llama 3 tokenizer, chat template, and reference parity`

## Notes

- `test-m4` is the M4 aggregate and checkpoint target (the Tokenizer_Test, the full-profile Parity_Test, Sweep_Test, Alternative_Probe_Test, the remaining property drivers, the broken-file refusal test and the Python acceptance test); `test-m1`, `test-m2` and `test-m3` run the earlier suites unchanged; `make test` runs all four in order and is the final milestone gate, so M1–M3 are re-checked only there, not at the M4 checkpoint.
- No sub-task is marked optional. Every test sub-task is either part of the `test-m4` aggregate or the gate of its own task, so none can be skipped — the same reasoning the M1, M2 and M3 plans used.
- Each property sub-task carries a comment tag `# Feature: m4-tokenizer-chat-template, Property <n>: <title>` in its test function and uses the shared `PBT` settings and the `COBOTRON_PBT` fast/full profile switch from `tests/python/harness.py`.
- The property tests drive the COBOL tokenizer only through `build/tok-cli` and `build/tokenizer-harness`, which CALL only the `TOKENIZER-*` and `PF-` entries, so the M2 FFI_Audit keeps passing with the drivers present; only the 8 MB `tokenizer.bin` is mapped, and only through `PF-MAP-FILE`.
- The milestone gate claims are id-for-id parity with the Reference_Tokenizer on the fixtures and the random sweep (tasks 6.3, 6.6), the byte-exact decode round trip (task 7.2), and the acceptance prompt's 42 ids (tasks 8.2, 8.3). The reference is authoritative and no fixture, expected id list or probe is widened to pass.
- Task 2.1 touches the shared `tools/tokenizer_format.py`; its gate re-runs `make test-m1` and must show `M1 TESTS: all passed` (exit 0), because the M1 reader contract (`open_tokenizer`, `READER_CHECKS`, `_check`, the M1 doc block) stays frozen and the two COBOL-added checks are added as a separate opt-in path.
- Per-task tests use the smallest input that proves the point (one byte string, one code point, one id pair, one pretoken, the 24 fixtures); the full random sweep, the full alternative probes, the full property profiles and the `tokenizer.json` SHA-256 acceptance run only at the checkpoint (task 9) and the final gate (task 10).

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1", "1.2", "1.3", "2.1"] },
    { "id": 1, "tasks": ["3.1", "4.1"] },
    { "id": 2, "tasks": ["3.2", "4.2"] },
    { "id": 3, "tasks": ["5.1"] },
    { "id": 4, "tasks": ["5.2"] },
    { "id": 5, "tasks": ["5.3"] },
    { "id": 6, "tasks": ["5.4"] },
    { "id": 7, "tasks": ["5.5"] },
    { "id": 8, "tasks": ["5.6"] },
    { "id": 9, "tasks": ["6.1"] },
    { "id": 10, "tasks": ["6.2"] },
    { "id": 11, "tasks": ["6.3"] },
    { "id": 12, "tasks": ["6.4", "6.5", "6.6"] },
    { "id": 13, "tasks": ["7.1"] },
    { "id": 14, "tasks": ["7.2"] },
    { "id": 15, "tasks": ["8.1"] },
    { "id": 16, "tasks": ["8.2"] },
    { "id": 17, "tasks": ["8.3"] },
    { "id": 18, "tasks": ["10.1"] },
    { "id": 19, "tasks": ["10.2"] }
  ]
}
```
