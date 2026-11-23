# Implementation Plan: M7b native-float compiler patch

## Overview

The plan builds the native-float `cobc` patch earliest-stage-first exactly as
the design and the roadmap's "patch the compiler" fix require: first the
reproducible toolchain plumbing (checksum, build script, `make` targets); then
the opt-in `-fnative-float` flag; then the eligibility predicate and native code
generation for arithmetic, then for comparison, then for the four transcendental
intrinsics (`FUNCTION EXP`/`SQRT`/`SIN`/`COS`) lowered to the C library
`exp`/`sqrt`/`sin`/`cos`; then the exclusions and the flag-off byte-identity
guarantee; then the optional `COMP-5` integer path (stretch); then the
`Makefile` integration; then the three comprehensive tests
(differential, codegen audit, microbenchmark); then the single committed
Patch_File and its README reproduced through `make toolchain`; and finally the
gate: `make test` green under both compilers with the acceptance ids unchanged.

The implementation languages are fixed by the design: **C** for the edits to
GnuCOBOL 3.2's `cobc` source (`cobc/flag.def`, `cobc/typeck.c`, `cobc/codegen.c`)
inside the git-ignored `toolchain/work/` tree — these are edits to the GPL
compiler, delivered as one committed `.patch`, **not** C source added to this
repository, so the "no project C" rule holds; **shell** for `build-toolchain.sh`
and the per-task probe gates under `tests/integration/`; **GNU make** for the
targets; and **Python 3.12 + Hypothesis** (both already pinned in `.venv`) for
the three comprehensive test harnesses under `tools/` and `tests/python/`.

Two build flows, kept apart (this resolves the patch-vs-build ordering):

- **Development flow** — the compiler source is edited in place in
  `toolchain/work/gnucobol-3.2/` and rebuilt incrementally with `make
  toolchain-dev` (GnuCOBOL's own `make` is incremental, so editing one
  `cobc/*.c` relinks `cobc` in seconds, not the several-minute full build). Every
  compiler-internal task gates on a small, fast behavioral probe against the
  dev-built `build/toolchain/bin/cobc`.
- **Reproducible flow** — `make toolchain` does download → verify → wipe →
  unpack → apply the committed `toolchain/native-float.patch` → configure →
  build → install → verify the flag, from the pristine tarball. This is the slow
  checkpoint/gate target and is proven once the Patch_File exists (task 8.1); it
  wipes `toolchain/work/`, so it is run only after the edits are captured in the
  patch.

Conventions for every task (from the project steering):

- Every leaf task ends with a gate: "Gate: `<make command>` -> last line
  `<line>`, exit 0". The task is done only after the gate has been run and its
  last lines and exit code shown. A clean compile is never a gate: every gate
  here runs real behavior (the patched compiler accepts the flag, a probe's
  generated C is native/decimal as required, a probe's numbers agree with the
  stock build, a byte-for-byte comparison, a speedup, the acceptance ids).
- Every gate is a `make` command. Nothing is run by calling `python`,
  `.venv/bin/python`, or a script directly.
- **COBOL/compiler builds run one at a time.** Every task below compiles COBOL
  or rebuilds the compiler in its gate, so the dependency graph is fully
  sequential (two concurrent `make` builds corrupt each other — the M3 lesson).
  The only nominally independent work is drafting the three comprehensive test
  harnesses' separate source files (tasks 7.1, 7.2, 7.5); the graph still
  serializes them because each of their gates invokes the one patched `cobc`
  (see the Task Dependency Graph note).
- Property drivers run the **fast** profile (~50 examples, the `make t` default)
  per task and the **full** profile (>=100 examples, `COBOTRON_PBT=full`) at the
  two checkpoints (tasks 4 and 9) and the final gate (task 10). Each test task
  marks fast or full.
- After a task, run only that task's own gate. The slow costs — the reference
  compiler build, the reproducible `make toolchain`, the full property profiles,
  the microbenchmark, and `make test` under both compilers — run only at the
  checkpoints and the final gate, never per task.
- Make targets carry real dependencies (the M3-M6 idiom): the compiler rebuilds
  only the `cobc` object that changed; `build/cobotron` and the test binaries
  relink only when a source they use changed.
- Documentation is updated in the same task that changes behavior:
  `docs/toolchain.md` in task 1.1, the `Makefile` help lines alongside each new
  target, and the Patch_Readme in task 8.1.
- Any task that uses a non-obvious COBOL or compiler feature records it in one
  sentence in its result (the maintainer does not read COBOL).
- No test sub-task is marked optional with `*` — in this project tests are
  mandatory gates, not optional (the M1-M6 precedent). The single exception is
  the `COMP-5` integer-native path (task 5.1), which Requirement 7 defines as a
  stretch goal whose absence is not a failure; it alone carries the `*`.

## Tasks

- [x] 1. Toolchain acquisition and build infrastructure

  - [x] 1.1 Commit the source checksum and build script; wire the toolchain make targets
    - Create `toolchain/gnucobol-3.2.sha256` pinning
      `3bb48af46ced4779facf41fdc2ee60e4ccb86eaa99d010b36685315df39c2ee2` (R1.6,
      R2.5). Create `toolchain/build-toolchain.sh` taking a mode argument: `ref`
      (reference, pristine), `patched` (reproducible), `dev` (in-place
      incremental). The script downloads the Pristine_Source into
      `toolchain/work/` (R1.1), computes its SHA-256 and compares it with the
      pinned value (R1.2), and on a match wipes any existing files and unpacks
      into `toolchain/work/` (R1.5, R2.1, R2.2, R2.6). `patched` mode applies
      `toolchain/native-float.patch` (created in task 8.1) and, until that file
      exists, aborts with a clear "patch not yet generated" diagnostic; `ref`
      skips the patch (R6.2). The script then runs `./configure --prefix=<p> &&
      make && make install` with `<p>` = `build/toolchain` (`patched`/`dev`) or
      `build/toolchain-ref` (`ref`) (R2.3). `dev` mode skips download/verify/wipe
      and the patch, doing only the incremental `make && make install` from the
      already-configured work tree. After a `patched`/`dev` build the script
      verifies `cobc` accepts `-fnative-float` (R8.6) and exits non-zero if not
      (R8.7). Add `.PHONY` targets `toolchain` (`patched`), `toolchain-ref`
      (`ref`), `toolchain-dev` (`dev`) with `## ...` help lines. Confirm
      `.gitignore` keeps `toolchain/work/` and `build/` ignored while
      `toolchain/*.sha256`, `*.sh`, `*.patch`, `*.README.md` stay tracked (R2.4).
    - Ensure `toolchain/work/gnucobol-3.2/` is a pristine, configured tree before
      any edit (re-unpack from the pinned tarball if the design-investigation
      probe left it dirty), so the diff captured in task 8.1 is minimal and adds
      no file (R3.2, R3.3).
    - Create `docs/toolchain.md`: the three modes, where the patched/reference
      `cobc` land, and why produced binaries need the `libcob` rpath.
    - Compiler note to record: `cobc` is GnuCOBOL's COBOL-to-C compiler driver; a
      patched 3.2 `cobc` links `libcob.so.4`, which differs from the system
      3.1.2 `libcob`, so binaries it produces need a runtime search path (rpath)
      to `build/toolchain/lib` (wired in task 6.1).
    - _Requirements: 1.1, 1.5, 1.6, 1.7, 2.1, 2.2, 2.3, 2.4, 2.5_
    - Gate: `make toolchain-dev` -> `build/toolchain/bin/cobc --version` prints `cobc (GnuCOBOL) 3.2.0`, last line `TOOLCHAIN-DEV: build/toolchain/bin/cobc ready`, exit 0

  - [x] 1.2 Checksum-mismatch and download-failure smoke test (`make test-toolchain`)
    - Create `tests/integration/toolchain-verify.sh` and a `.PHONY test-toolchain`
      target. Run `build-toolchain.sh`'s verify step against a deliberately wrong
      pinned value and assert it writes a diagnostic naming **both** the computed
      and the pinned SHA-256 and exits non-zero without unpacking or building
      (R1.3); simulate a retrieval failure (unreachable source) and assert it
      writes a download-failure diagnostic and exits non-zero without hashing,
      unpacking, or building (R1.4); assert a re-unpack over a populated work tree
      removes the old files first (R2.6). The script must not re-download the real
      tarball or rebuild the compiler, so this gate stays fast.
    - _Requirements: 1.3, 1.4, 2.6_
    - Gate: `make test-toolchain` -> last line `TOOLCHAIN TESTS: all passed`, exit 0

- [x] 2. The -fnative-float flag, eligibility, and native code generation

  - [x] 2.1 Register the `-fnative-float` flag in `cobc/flag.def`
    - Edit `toolchain/work/gnucobol-3.2/cobc/flag.def`: add the single
      `CB_FLAG (cb_flag_native_float, 1, "native-float", …)` line (default 0,
      opt-in). Rebuild with `make toolchain-dev`. Create
      `tests/integration/native-flag.sh` and a `.PHONY test-native-flag` target
      that asserts the patched `cobc` accepts `-fnative-float` and
      `-fno-native-float` on a `-fsyntax-only` compile of a trivial program and
      that `cobc --help` lists the flag.
    - Compiler note to record: `flag.def` is an X-macro table; the one line
      auto-expands (through the existing `#include "flag.def"` blocks) into the
      variable declaration, its `= 0` definition, and the getopt long-option
      handlers, so no hand-written option-parsing code is added.
    - _Requirements: 4.1, 8.6, 8.7_
    - Gate: `make test-native-flag` -> last line `NATIVE-FLAG: -fnative-float accepted (default off)`, exit 0

  - [x] 2.2 Eligibility predicate and native arithmetic store for COMP-2 targets
    - Edit `cobc/typeck.c`: add `native_float_operand_ok()` and
      `native_float_eligible()` (per the design's predicate — usage
      FLOAT/DOUBLE, numeric literal, or ZERO eligible; ROUNDED via `CB_PURPOSE`,
      ON SIZE ERROR via `ex_handler`/`not_ex_handler`, reference modification,
      `**`, and `CB_TAG_INTRINSIC` all excluded) and `build_native_assign()`
      returning the `$n` typed funcall `CB_BUILD_FUNCALL_3(target, op, val)`;
      guard it before the stock tails in `cb_emit_arithmetic()` so the `else`
      runs the stock code verbatim. Edit `cobc/codegen.c`: add the
      `output_funcall_typed` case `$n` and the recursive
      `output_native_float_expr`/`output_native_float_read`, emitting the COMP-2
      store and COMP-2 operand read as inline C `double`. Rebuild with `make
      toolchain-dev`. Create `tests/integration/native-arith.sh` and a `.PHONY
      test-native-arith` target: a small probe over covered `COMPUTE`, `ADD`,
      `SUBTRACT`, `MULTIPLY`, `DIVIDE` on `COMP-2` fields; assert `cobc -C` with
      the flag shows inline `double` operators and **no** `cob_decimal_*` call for
      those lines, and that the probe's printed values equal the stock-compiled
      probe's within `1e-12`.
    - Compiler note to record: a `cobc` funcall whose name starts with `$` is
      lowered by `output_funcall_typed()` to inline C using `output_data()` (the
      same mechanism as the stock `$F` "move one character"), so the native path
      emits plain C with no runtime call.
    - _Requirements: 4.2, 4.3, 4.4, 4.7_
    - **Property 1 (partial): the native path agrees with the decimal path within 1e-12 for COMP-2**
    - **Validates: Requirements 4.2, 4.7**
    - Gate: `make test-native-arith` -> last line `NATIVE-ARITH: all probes native and agree`, exit 0

  - [x] 2.3 COMP-1 widen-on-read, narrow-once-on-store, and literal/ZERO operands
    - Extend `cobc/codegen.c`'s `$n` path: a `COMP-1` operand read widens to C
      `double`; a `COMP-1` target narrows the computed `double` to `float`
      exactly once, at the store; a numeric literal is emitted as a C `double`
      constant built from the literal's `data`/`scale`/`sign`; `ZERO` emits
      `0.0`. Rebuild with `make toolchain-dev`. Extend the `native-arith.sh`
      corpus with `COMP-1` targets and operands, mixed `COMP-1`/`COMP-2`
      statements, and literal/`ZERO` operands; assert native emission with a
      single `(float)` narrow at each `COMP-1` store and agreement within
      `1e-12`.
    - _Requirements: 4.4, 4.5, 4.6_
    - **Property 1 (partial): COMP-1 widen-on-read and narrow-once-on-store agree within 1e-12**
    - **Validates: Requirements 4.5, 4.6**
    - Gate: `make test-native-arith` -> last line `NATIVE-ARITH: all probes native and agree`, exit 0

  - [x] 2.4 Native numeric comparison
    - Edit `cobc/typeck.c`: in `cb_build_cond_default()`, before the stock
      `cob_cmp`/optim path, return the `$k` typed funcall when both sides are
      operand-eligible. Edit `cobc/codegen.c`: add the `output_funcall_typed`
      case `$k` emitting the sign of `left - right` via C `double` comparisons,
      matching the integer-sign contract `cb_build_cond` compares against zero.
      Rebuild with `make toolchain-dev`. Create `tests/integration/native-cmp.sh`
      and a `.PHONY test-native-compare` target: probes with `IF` comparisons
      (`<`, `>`, `=`, `<=`, `>=`, `<>`) over float operands; assert native
      comparison is emitted and the branch taken matches the stock build across
      constructed values (including ties and sign changes).
    - _Requirements: 4.8_
    - **Property 2 (partial): a covered comparison compiles to the native path and yields the correct truth value**
    - **Validates: Requirements 4.8**
    - Gate: `make test-native-compare` -> last line `NATIVE-COMPARE: covered comparisons native and match stock`, exit 0

  - [x] 2.5 Confirm every exclusion stays on the decimal path
    - Create `tests/integration/native-exclude.sh` and a `.PHONY
      test-native-exclude` target with one probe statement per exclusion kind:
      `ROUNDED` (R5.1), `ON SIZE ERROR` (R5.2), reference modification of an
      operand or target (R5.3), a non-Eligible_Operand such as a `COMP-3` or
      `DISPLAY` item (R5.4), `**` exponentiation (R5.5), and an intrinsic
      function that is **not** a Covered_Intrinsic, such as `FUNCTION LOG`
      (R5.6). Assert each, with the flag on, compiles to a `cob_decimal_*` call
      (the decimal path). `FUNCTION EXP`/`SQRT`/`SIN`/`COS` are no longer
      excluded — they move to the native path in task 2.6 — so drop them from
      this corpus and use a non-covered intrinsic here. Fix any predicate gap
      found here in `cobc/typeck.c` and rebuild with `make toolchain-dev`.
    - _Requirements: 5.1, 5.2, 5.3, 5.4, 5.5, 5.6_
    - **Property 3: excluded statements stay on the decimal path**
    - **Validates: Requirements 5.1, 5.2, 5.3, 5.4, 5.5, 5.6**
    - Gate: `make test-native-exclude` -> last line `NATIVE-EXCLUDE: all excluded statements stay decimal`, exit 0

  - [x] 2.6 Native transcendental intrinsics (EXP/SQRT/SIN/COS) via libm
    - Edit `cobc/typeck.c`: extend `native_float_operand_ok()` so a
      `CB_TAG_INTRINSIC` node is eligible when its function is one of
      `FUNCTION EXP`, `FUNCTION SQRT`, `FUNCTION SIN`, or `FUNCTION COS` and its
      single argument subtree passes the same operand test (previously every
      intrinsic was excluded). Edit `cobc/codegen.c`: add the INTRINSIC case to
      `output_native_float_expr` so a Covered_Intrinsic emits a direct C library
      call `exp(...)`/`sqrt(...)`/`sin(...)`/`cos(...)` with the argument
      recursed, and no `cob_intr_*` call. Rebuild with `make toolchain-dev`.
      Create `tests/integration/native-intrinsic.sh` and a `.PHONY
      test-native-intrinsic` target: a probe over `FUNCTION EXP`, `FUNCTION
      SQRT`, `FUNCTION SIN`, `FUNCTION COS` on `COMP-2`/`COMP-1` arguments
      (including a compound argument such as `FUNCTION EXP (A - B)`); assert
      `cobc -C` with the flag shows the bare `exp`/`sqrt`/`sin`/`cos` call and
      **no** `cob_intr_*` or `cob_decimal_*` call for those lines, and that the
      probe's printed values agree with the stock-compiled probe within the
      combined tolerance `|native - decimal| <= max(1e-12, 1e-9 * max(|native|,
      |decimal|))`. Confirm no new link flag is needed beyond the
      `libcob`->`libm` link the produced binary already carries.
    - Compiler note to record: the native path names `exp`/`sqrt`/`sin`/`cos`
      directly in the generated C; these resolve through `libm`, which `libcob`
      already links, so no extra `-l` flag is added. This is compiler-generated
      C, not a COBOL `CALL` to a float-returning function, so the "no project C"
      rule and the FFI audit are both still satisfied and no `cobol/` source
      changes.
    - _Requirements: 4.9, 4.10, 5.6, 10.10_
    - **Property 1 (partial): a Covered_Intrinsic value agrees with the decimal path within the combined abs/rel tolerance**
    - **Validates: Requirements 4.9, 4.10, 10.10**
    - Gate: `make test-native-intrinsic` -> last line `NATIVE-INTRINSIC: exp/sqrt/sin/cos native via libm and agree`, exit 0

- [x] 3. Flag-off invariance against the reference compiler

  - [x] 3.1 Build the Reference_Compiler and prove flag-off byte identity
    - Run `make toolchain-ref` to build the pristine (unpatched) `cobc` into
      `build/toolchain-ref` (slow; built once, a checkpoint cost). Create
      `tests/integration/native-identity.sh` and a `.PHONY test-native-identity`
      target: for a small corpus (a covered-statement program, an
      excluded-statement program, and the runtime hot files
      `cobol/rmsnorm.cob`, `cobol/rope.cob`, `cobol/ffn.cob`), translate with the
      flag-**off** patched `cobc -C` and with the reference `cobc -C`, mask only
      the three provenance comment lines ("Generated at" via a fixed
      `SOURCE_DATE_EPOCH`, "GnuCOBOL build date", "Compile command"), and require
      byte-for-byte identity with zero differing bytes.
    - _Requirements: 6.1, 6.2, 6.3, 10.1_
    - **Property 4: with the flag off, generated C is byte-for-byte the reference's**
    - **Validates: Requirements 6.1, 6.2, 6.3, 10.1**
    - Gate: `make test-native-identity` -> last line `NATIVE-IDENTITY: all programs byte-identical`, exit 0

- [x] 4. Checkpoint - native compiler behaves end to end
  - Ensure all native probe gates pass together against the dev-built compiler:
    run `make test-native-flag`, `make test-native-arith`, `make
    test-native-compare`, `make test-native-intrinsic`, `make
    test-native-exclude`, and `make test-native-identity` in sequence. Ask the
    user if questions arise.
  - Gate: `make test-native-flag && make test-native-arith && make test-native-compare && make test-native-intrinsic && make test-native-exclude && make test-native-identity` -> last line `NATIVE-IDENTITY: all programs byte-identical`, exit 0

- [ ] 5. Optional COMP-5 integer-native path (stretch, Requirement 7)

  - [ ]* 5.1 Integer-native arithmetic for signed COMP-5 ADD/SUBTRACT/MULTIPLY
    - Stretch goal; skipping it is not a failure. Edit `cobc/typeck.c`: add
      `native_int_eligible()` admitting an `ADD`/`SUBTRACT`/`MULTIPLY` (never
      `DIVIDE`) whose target and every operand is a 4- or 8-byte signed
      `CB_USAGE_COMP_5` item with no `ROUNDED`, no `ON SIZE ERROR`, and no
      reference modification, emitting the `$i` typed funcall; everything else
      stays decimal. Edit `cobc/codegen.c`: add the `$i` case emitting
      `int64_t` arithmetic narrowed to the target width. Rebuild with `make
      toolchain-dev`. Create `tests/integration/native-int.sh` and a `.PHONY
      test-native-int` target: assert eligible `COMP-5` add/sub/mul go native
      `int64` and equal the stock build bit-for-bit (modular `int64`), and that a
      `DIVIDE` or any non-`COMP-5` operand stays decimal. The flag-off
      byte-identity of task 3.1 covers this path too (R7.3).
    - _Requirements: 7.1, 7.2_
    - **Property 5: the integer-native path agrees exactly and DIVIDE/non-COMP-5 stay decimal**
    - **Validates: Requirements 7.1, 7.2**
    - Gate: `make test-native-int` -> last line `NATIVE-INT: comp-5 add/sub/mul native and exact, divide decimal`, exit 0

- [x] 6. Build system integration

  - [x] 6.1 Select the patched compiler, pass the flag, and set the rpath
    - Edit the `Makefile` per the design: detect `build/toolchain/bin/cobc` and,
      when `COBC` is not overridden, set `COBC` to it and
      `NATIVE_FLAGS := -fnative-float -Q "-Wl,-rpath,$(abspath build/toolchain/lib)"`
      (R8.1, R8.3, R8.4); fall back to stock `cobc` with no flag and no rpath
      when the patched compiler is absent (R8.2); and use stock with neither when
      `COBC=cobc` is set, even if the patched compiler exists (R8.5). Fold
      `NATIVE_FLAGS` into both `COBFLAGS` and `OBJ_COBFLAGS` so operator objects
      and the final link both carry the flag and rpath. Create
      `tests/integration/native-make.sh` and a `.PHONY test-native-make` target
      asserting the three selection cases: with the patched compiler present and
      no override, a freshly built tiny binary binds `build/toolchain/lib/libcob.so.4`
      (`ldd` check) and was compiled with `-fnative-float`; with `COBC=cobc`,
      neither the flag nor the rpath is applied. Add the `## ...` help line for
      the new target.
    - Compiler note to record: `cobc` rejects a bare `-Wl,...`; `-Q <arg>` passes
      `<arg>` straight to the linker, which is how the `libcob` rpath reaches the
      produced binary.
    - _Requirements: 8.1, 8.2, 8.3, 8.4, 8.5_
    - Gate: `make test-native-make` -> last line `NATIVE-MAKE: compiler, flag and rpath selection correct`, exit 0

- [x] 7. The three comprehensive tests

  - [x] 7.1 Differential_Test (`tools/native_diff.py`, `tests/python/test_native_diff.py`, COBOL corpus)
    - Create a Hypothesis-driven harness that compiles one float-exercising
      program (at least one Covered_Statement, including a Covered_Intrinsic such
      as `FUNCTION EXP`) with the patched compiler + `-fnative-float` and with the
      stock compiler, runs both, and compares their emitted numeric values in
      order (R9.1, R9.4): pass only when the counts match, every pure-arithmetic
      pair differs by <= `1e-12`, and every pair that flows through a
      Covered_Intrinsic satisfies the combined tolerance `|native - decimal| <=
      max(1e-12, 1e-9 * max(|native|, |decimal|))` (R9.5). Constrain generated
      numeric-comparison operands so each pair is either exactly equal or
      separated by more than the stock decimal comparison's ~1e-7 resolution, and
      document that the native IEEE compare is intentionally finer than stock's
      ~7-digit decimal compare (R9.8). Report and exit non-zero without comparing
      if either compilation fails (R9.2) or either run exits non-zero (R9.3), and
      on a count mismatch or any over-tolerance pair name the offending value
      (R9.6). Add a `.PHONY test-native-diff` target (R9.7) and its help line. Tag
      the property driver `Feature: m7-native-float-compiler, Property 1`. Include
      the two control cases (a program that fails to compile, a count mismatch) so
      the failure paths are exercised. If task 5.1 was implemented, add the
      `COMP-5` agreement case here and tag `Property 5`. Run at the fast profile
      per task.
    - _Requirements: 9.1, 9.2, 9.3, 9.4, 9.5, 9.6, 9.7, 9.8_
    - **Property 1 (full): the native path agrees with the decimal path within the per-value tolerance**
    - **Validates: Requirements 4.2, 4.5, 4.6, 4.7, 4.8, 4.9, 9.4, 9.5, 9.6, 9.8**
    - Gate: `make test-native-diff` -> last line `NATIVE-DIFF TESTS: all passed`, exit 0

  - [x] 7.2 Codegen_Audit harness, corpus, and flag-off identity sweep
    - Create `tools/native_codegen_audit.py` and
      `tests/python/test_native_codegen.py`: a classifier that translates a
      program with `cobc -C` and, keyed off the per-statement `/* Line: N :
      STMT : file */` comment, labels each statement native (inline `double`/
      `float` with no `cob_decimal_*`, and for an intrinsic a direct
      `exp`/`sqrt`/`sin`/`cos` call with no `cob_intr_*`) or decimal
      (`cob_decimal_*`/`cob_intr_*` present). Build the corpus of at least one
      program per kind (a Covered_Statement, `ROUNDED`, `ON SIZE ERROR`, operand
      reference modification, a non-Eligible_Operand, `**`, a Covered_Intrinsic
      `FUNCTION EXP`, and a non-covered intrinsic `FUNCTION LOG`) (R10.6). The
      audit first translates each corpus program with the flag-**off** patched
      `cobc` and the reference `cobc`, masks the three provenance lines, and
      requires byte-for-byte identity (R10.1, R10.5), reporting the differing
      program on failure. Add the `.PHONY test-native-codegen` target (R10.5) and
      its help line. Tag `Property 4`. Run at the fast profile per task.
    - _Requirements: 6.1, 10.1, 10.5, 10.6_
    - **Property 4 (full over the audit corpus): flag-off generated C is byte-for-byte the reference's**
    - **Validates: Requirements 6.1, 6.2, 6.3, 7.3, 10.1**
    - Gate: `make test-native-codegen` -> last line `NATIVE-CODEGEN TESTS: all passed`, exit 0

  - [x] 7.3 Codegen_Audit: covered statements compile to the native path
    - Extend `tools/native_codegen_audit.py` / `tests/python/test_native_codegen.py`:
      with the flag on, confirm the corpus Covered_Statement compiles to the
      native path with no `cob_decimal_*` call for it (R10.7), and confirm the
      Covered_Intrinsic `FUNCTION EXP` program compiles to the native path,
      emitting a direct `exp` call with no `cob_intr_*`/`cob_decimal_*` call for
      that line (R10.10); report the offending statement and exit non-zero if a
      Covered_Statement or a Covered_Intrinsic went decimal (R10.4). Tag the
      property driver `Feature: m7-native-float-compiler, Property 2`. Run at the
      fast profile per task.
    - _Requirements: 10.4, 10.7, 10.10_
    - **Property 2 (full): covered statements compile to the native path**
    - **Validates: Requirements 4.2, 4.3, 4.4, 4.9, 10.7, 10.10**
    - Gate: `make test-native-codegen` -> last line `NATIVE-CODEGEN TESTS: all passed`, exit 0

  - [x] 7.4 Codegen_Audit: excluded statements stay on the decimal path
    - Extend the same harness: with the flag on, confirm each excluded corpus
      program (`ROUNDED` R10.2, `ON SIZE ERROR` R10.3, reference modification and
      non-Eligible_Operand R10.8, `**` and the non-covered intrinsic
      `FUNCTION LOG` R10.9) compiles to the decimal path; report the offending
      statement and exit non-zero if an excluded statement went native (R10.4).
      Tag the property driver `Feature: m7-native-float-compiler, Property 3`.
      Run at the fast profile per task.
    - _Requirements: 10.2, 10.3, 10.4, 10.8, 10.9_
    - **Property 3 (full): excluded statements stay on the decimal path**
    - **Validates: Requirements 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 10.2, 10.3, 10.8, 10.9**
    - Gate: `make test-native-codegen` -> last line `NATIVE-CODEGEN TESTS: all passed`, exit 0

  - [x] 7.5 Microbenchmark (`tools/native_bench.py`, Float_Hot_Path program)
    - Create a harness that times the Float_Hot_Path (a program representative of
      the runtime's per-token scalar float math, including at least one
      Covered_Intrinsic `FUNCTION EXP` component so the Speedup reflects the real
      per-token transcendental math, R11.7) built by the patched compiler +
      `-fnative-float` and by the stock compiler: at least 5 timed runs each after
      one discarded warm-up, same machine, workload, and environment (R11.1,
      R11.2); compute each build's median wall-clock and `Speedup = stock median
      / patched median` (R11.3); pass and exit 0 when `Speedup >= 20` (R11.4),
      else report the measured Speedup and exit non-zero (R11.5). Add the `.PHONY
      bench-native` target (R11.6) and its help line, noting it is a
      checkpoint-only cost. Append a short M7b result note to `docs/benchmarks.md`.
      Run this at the checkpoint, not per earlier task.
    - _Requirements: 11.1, 11.2, 11.3, 11.4, 11.5, 11.6, 11.7_
    - Gate: `make bench-native` -> last line `NATIVE-BENCH: speedup >= 20, PASS`, exit 0

- [x] 8. Patch artifact and reproducible build

  - [x] 8.1 Generate the single Patch_File and Patch_Readme; prove `make toolchain` reproduces
    - Produce `toolchain/native-float.patch` as one unified diff of
      `toolchain/work/gnucobol-3.2/` against the pristine tree, touching only the
      pre-existing `cobc/flag.def`, `cobc/typeck.c`, and `cobc/codegen.c`
      (including the Covered_Intrinsic eligibility in `typeck.c` and the
      `exp`/`sqrt`/`sin`/`cos` emission in `codegen.c`) and adding no new file
      (R3.1, R3.2, R3.3). Write `toolchain/native-float.README.md` describing the
      behavior the patch adds, naming the `-fnative-float` flag, the
      Covered_Statement conditions, and the four Covered_Intrinsics lowered to
      the C library calls (R3.5), listing exactly the three modified files and no
      others (R3.6), documenting that the native path performs IEEE-754 binary
      floating point in place of the decimal path's arbitrary-precision decimal
      arithmetic and that a Covered_Intrinsic is evaluated by the corresponding C
      library function in place of the decimal intrinsic runtime (R3.7), and
      stating the GPL-3.0 license (R3.8). Extend
      `tests/integration/toolchain-verify.sh` (the `make test-toolchain` target)
      to assert the patch applies with zero rejects (R3.4), modifies only the
      three pre-existing files, adds none, and that the README names the flag,
      the files, the Covered_Intrinsics, the IEEE-754-vs-decimal semantics, and
      GPL-3.0. Then run the reproducible `make toolchain` (download -> verify ->
      wipe -> unpack -> apply the committed patch -> build -> install -> verify
      the flag, R1 and R8.6/R8.7) and confirm the reproduced
      `build/toolchain/bin/cobc` still passes `make test-native-arith` and `make
      test-native-intrinsic`.
    - _Requirements: 1.2, 1.3, 3.1, 3.2, 3.3, 3.4, 3.5, 3.6, 3.7, 3.8, 8.6, 8.7_
    - Gate: `make toolchain` -> last line `TOOLCHAIN: patched cobc built, -fnative-float verified`, exit 0

- [x] 9. Checkpoint - full native suites at full profile
  - Run the full-profile native property suites and the microbenchmark against
    the reproduced patched compiler: `COBOTRON_PBT=full make test-native-diff`,
    `COBOTRON_PBT=full make test-native-codegen`, and `make bench-native`. Also
    re-run `make test-toolchain`, `make test-native-intrinsic`, and `make
    test-native-make`. Ask the user if questions arise.
  - Gate: `COBOTRON_PBT=full make test-native-diff && COBOTRON_PBT=full make test-native-codegen && make bench-native` -> last line `NATIVE-BENCH: speedup >= 20, PASS`, exit 0

- [-] 10. Final gate - M7b milestone
  - Run `make test` with the patched compiler as default: it must complete green
    (R12.1), last line `M5 TESTS: all passed`. Run `make test COBC=cobc`: the
    whole suite must complete green on the stock compiler (R12.2), last line
    `M5 TESTS: all passed`. Run `make test-m6` with the patched compiler: the
    greedy Acceptance_Prompt must emit exactly the fixture `answer_ids`
    `[791, 6864, 315, 28702, 374, 73276, 13]` (R12.4, R12.5), last line
    `M6 TESTS: all passed`.
  - Verify the patch loosened nothing: `git status --porcelain tests/fixtures`
    is empty (no committed fixture changed) and no numeric tolerance in the
    repository was widened from its version-controlled value (R12.3). Show the
    last lines and exit code of each command.
  - Commit the milestone with a conventional-commit message, for example
    `feat(m7b): native-float cobc patch, toolchain build, diff/codegen/bench tests`.
    Commit `toolchain/gnucobol-3.2.sha256`, `toolchain/build-toolchain.sh`,
    `toolchain/native-float.patch`, `toolchain/native-float.README.md`, the
    `Makefile` edits, the new `tools/` and `tests/` files, `docs/toolchain.md`,
    the `docs/benchmarks.md` note, the `.gitignore` line, and the spec documents.
    Do **not** commit `models/`, `build/`, `.venv/`, or `toolchain/work/`.
  - Ensure every command above passes; ask the user if questions arise.
  - Gate: `make test && make test COBC=cobc && make test-m6` -> last lines `M5 TESTS: all passed`, `M5 TESTS: all passed`, `M6 TESTS: all passed`, exit 0

## Notes

- Project convention (steering) over the generic workflow: tests are mandatory
  gates, not optional. Every leaf task's gate is a real `make` command whose
  printed line proves behavior, so no test sub-task is marked optional (`*`).
  The one `*` task is 5.1, the `COMP-5` integer-native path, which Requirement 7
  defines as a stretch goal whose absence is not a failure of this spec.
- Each design property is validated by a close-to-implementation fast gate and a
  full-profile comprehensive suite: Property 1 by tasks 2.2/2.3/2.6 (probes) and
  7.1 (`make test-native-diff`); Property 2 by tasks 2.4/2.6 (comparison and
  intrinsic probes) and 7.3; Property 3 by task 2.5 (probe) and 7.4; Property 4
  by task 3.1 (probe) and 7.2; Property 5 by the optional task 5.1; Property 6
  (the acceptance ids) by the final gate's `make test-m6` under the patched
  compiler.
- Fast per-task loop, slow costs only at checkpoints and the gate. The
  compiler-internal tasks (2.x, 3.1, 5.1) rebuild `cobc` incrementally with
  `make toolchain-dev` (seconds) and gate on small probes. The reference compiler
  build (3.1), the reproducible `make toolchain` (8.1), the full property
  profiles and the microbenchmark (9), and `make test` under both compilers (10)
  are the checkpoint/gate costs and are never wired into any per-task target.
- No C source is added to this repository. The compiler edits live only in the
  git-ignored `toolchain/work/` and are delivered as the one committed
  `toolchain/native-float.patch`; the FFI rule and `docs/wrappers.md` are
  unchanged because no `cobol/` program and no glibc/OpenBLAS entry point change.
- `docs/benchmarks.md` already exists (M7a); task 7.5 appends an M7b speedup
  note. The generated C the audits read lives only under the git-ignored
  `build/`, consistent with the no-committed-C rule.

## Task Dependency Graph

```json
{
  "waves": [
    { "id": 0, "tasks": ["1.1"] },
    { "id": 1, "tasks": ["1.2"] },
    { "id": 2, "tasks": ["2.1"] },
    { "id": 3, "tasks": ["2.2"] },
    { "id": 4, "tasks": ["2.3"] },
    { "id": 5, "tasks": ["2.4"] },
    { "id": 6, "tasks": ["2.5"] },
    { "id": 7, "tasks": ["2.6"] },
    { "id": 8, "tasks": ["3.1"] },
    { "id": 9, "tasks": ["5.1"] },
    { "id": 10, "tasks": ["6.1"] },
    { "id": 11, "tasks": ["7.1"] },
    { "id": 12, "tasks": ["7.2"] },
    { "id": 13, "tasks": ["7.3"] },
    { "id": 14, "tasks": ["7.4"] },
    { "id": 15, "tasks": ["7.5"] },
    { "id": 16, "tasks": ["8.1"] }
  ]
}
```

Graph note: the waves are strictly sequential because every task compiles COBOL
or rebuilds the compiler in its gate, and the project forbids two concurrent
`make`/`cobc` builds (the M3 corruption). The three comprehensive test harnesses
(7.1 differential, 7.2 codegen audit, 7.5 microbenchmark) write disjoint source
files, so their Python/COBOL authoring is independent and could be drafted
concurrently; they are nonetheless placed in separate waves because each gate
invokes the one patched `cobc`, and running those builds at the same time would
break them. Tasks 7.3 and 7.4 further depend on 7.2 (they extend its harness
file). Checkpoint tasks (4, 9) and the final gate (10) are excluded from the
graph per the scheduling rules; 5.1 is the optional stretch path and may be
skipped without affecting later waves.
