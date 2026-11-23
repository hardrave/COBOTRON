# Requirements Document

## Introduction

M7b of the COBOTRON roadmap is the compiler fix that follows the M7a
measurement. M7a established, with evidence recorded in `docs/benchmarks.md` and
`spikes/NOTES.md`, that COBOL float arithmetic is slow because `cobc` lowers
every `COMPUTE` over `COMP-2` fields into a chain of GnuCOBOL `cob_decimal_*`
GMP arbitrary-precision decimal calls (about 0.7 microseconds per operation),
and that OpenBLAS is not the bottleneck (more threads make the runtime slower,
not faster). The roadmap's M7 split names the fix: patch the compiler.

This document covers **M7b, the native-float compiler patch**. The project
forbids adding C source of its own (`tech.md`, `foreign-calls.md`), so the hot
loops cannot be rewritten in C. GnuCOBOL is GPL and compiles COBOL to C, so the
fix is a patch to `cobc` itself: an opt-in flag that makes the compiler emit
plain C `double` arithmetic in place of the decimal runtime calls when, and only
when, a statement's target and every operand is a 32-bit or 64-bit binary float
(`COMP-1`/`COMP-2`), a numeric literal, or `ZERO`, and the statement carries no
rounding or size-error handling and no reference modification. The same flag
also lowers four transcendental intrinsics — `FUNCTION EXP`, `FUNCTION SQRT`,
`FUNCTION SIN`, and `FUNCTION COS` — to their C library counterparts (`exp`,
`sqrt`, `sin`, `cos`) when the function's argument is built only from those same
float operands. Every other intrinsic and every other statement keeps the
existing decimal code path. With the flag off, the compiler's output is provably
unchanged.

The deliverable is a single, documented, GPL-3.0 patch plus the tooling to build
and use the patched compiler and to prove it correct: a build script that
reproduces the patched `cobc` from a verified pristine GnuCOBOL 3.2 release, a
`Makefile` integration that uses the patched compiler when present and can be
forced back to the stock system compiler, and three tests (a differential
numeric test, a generated-C audit, and a microbenchmark). The patch must speed
up the float hot path without changing any numeric result beyond rounding and
without weakening any existing tolerance or fixture.

Facts that shape the requirements (from `roadmap.md`, `tech.md`,
`foreign-calls.md`, and `workflow.md` steering, the M7a `docs/benchmarks.md` and
`spikes/NOTES.md`, the `Makefile`, and the M1 `tests/fixtures/acceptance.json`):

- The stock system compiler is GnuCOBOL 3.1.2 (`tech.md`: Ubuntu 24.04 ships
  3.1.2 as `gnucobol3`). The patch starts from the GnuCOBOL 3.2 release source.
  A patched 3.2 `cobc` links against a 3.2 `libcob` that differs from the system
  3.1.2 `libcob`, so binaries it produces need a runtime library search path to
  the patched `libcob`.
- `cobc -C` translates a COBOL source to C without assembling or linking it, so
  the generated C can be inspected and compared byte for byte. M7a used exactly
  this to show the `cob_decimal_*` lowering of a `COMP-2` `COMPUTE`.
- The decimal code path is recognizable in the generated C by its
  `cob_decimal_*` runtime-library calls; the native path is recognizable by
  inline C `double` (or `float`) operators with no such calls.
- `COMP-1` is a C `float`, `COMP-2` is a C `double` (`spikes/NOTES.md`,
  `tech.md`). `COMP-5` with a 4-byte or 8-byte signed PICTURE is a native-endian
  C `int`/`int64_t`.
- `tests/fixtures/acceptance.json` pins the greedy `answer_ids`
  `[791, 6864, 315, 28702, 374, 73276, 13]` for the prompt "What is the capital
  of Poland?"; the committed runtime reproduces them (M7a Acceptance check).
- Every test and build step is invoked through `make`; nothing is run by calling
  `python`, `.venv/bin/python`, or a shell script directly (`workflow.md`).
  Correctness is numeric and the transformers/numpy reference is ground truth;
  no fixture and no tolerance is loosened to make a check pass (`workflow.md`).
- `build/` is git-ignored and is not readable by the agent; `models/`, `build/`,
  and `.venv/` are never committed (`workflow.md`, `.gitignore`). The unpacked
  compiler source must therefore live somewhere readable and git-ignored, not
  under `build/` or a temporary directory.

Out of scope for M7b: any change to a `cobol/` program's algorithm or numeric
output; the streaming TUI (M8); the installer and clean-clone suite (M9);
optimizing anything other than the compiler's lowering of pure float and
(optionally) simple integer statements. The optional `COMP-5` integer-native
path (Requirement 7) is a stretch goal: its absence is not a failure of this
spec. A float `MOVE` is not a Covered_Statement: stock `cobc` already compiles a
same-usage float `MOVE` (COMP-2 to COMP-2, or COMP-1 to COMP-1) to a direct byte
copy with no decimal runtime call, and a cross-usage or literal-to-float `MOVE`,
which does use the `cob_move` runtime, is left on the stock path because such
conversions are not the arithmetic hot path.

## Glossary

- **Native_Float_Patch**: the M7b deliverable as a whole, a single GPL-3.0 patch
  to GnuCOBOL 3.2 plus the build script, `Makefile` integration, documentation,
  and tests that accompany it.
- **Patch_File**: the one patch file, committed under the Toolchain_Dir, that
  modifies the GnuCOBOL compiler source to add the Native_Float_Flag and its
  code generation.
- **Patch_Readme**: the committed documentation accompanying the Patch_File that
  describes what the Native_Float_Patch does, which files it changes, its exact
  semantic differences from the stock compiler, and its license.
- **Patched_Compiler**: the `cobc` built from the pristine GnuCOBOL 3.2 source
  with the Patch_File applied, installed under `build/toolchain`.
- **Stock_Compiler**: the unpatched `cobc` already installed on the system
  (GnuCOBOL 3.1.2 per `tech.md`), selected when a developer sets `COBC=cobc`;
  its arithmetic always uses the Decimal_Path.
- **Reference_Compiler**: a `cobc` built from the same Pristine_Source as the
  Patched_Compiler but with the Native_Float_Patch not applied; used only as the
  byte-for-byte baseline for the flag-off generated C.
- **Native_Float_Flag**: the opt-in `cobc` command-line flag the Patch_File
  adds, absent by default, that enables the Native_Path for a Covered_Statement.
- **Covered_Statement**: a `COMPUTE`, `ADD`, `SUBTRACT`, `MULTIPLY`,
  `DIVIDE`, or numeric comparison whose target is an Eligible_Operand, whose
  every operand is either an Eligible_Operand or a Covered_Intrinsic reference
  whose single argument is composed only of Eligible_Operands and the `+`, `-`,
  `*`, `/` of those, and which carries no `ROUNDED` phrase, no `ON SIZE ERROR`
  phrase, and no reference modification.
- **Eligible_Operand**: a `COMP-1` item, a `COMP-2` item, a numeric literal, or
  the figurative constant `ZERO`.
- **Covered_Intrinsic**: one of the four intrinsic functions `FUNCTION EXP`,
  `FUNCTION SQRT`, `FUNCTION SIN`, or `FUNCTION COS`, which the Native_Path
  lowers to the corresponding C library function `exp`, `sqrt`, `sin`, or `cos`.
  Every other intrinsic function is not a Covered_Intrinsic and keeps the
  Decimal_Path.
- **Native_Path**: generated C that performs the arithmetic or comparison of a
  Covered_Statement with inline C `double` (and, at a `COMP-1` store, `float`)
  operators and no `cob_decimal_*` call, evaluating any Covered_Intrinsic in the
  statement by a direct C library call (`exp`, `sqrt`, `sin`, `cos`) rather than
  the decimal intrinsic runtime.
- **Decimal_Path**: generated C that performs the arithmetic or comparison
  through GnuCOBOL `cob_decimal_*` runtime-library calls, the stock lowering.
- **Integer_Native_Path**: the optional generated C that performs a simple
  `ADD`, `SUBTRACT`, or `MULTIPLY` over 4-byte or 8-byte signed `COMP-5`
  operands with inline C `int64_t` operators and no `cob_decimal_*` call.
- **Toolchain_Build_Script**: the committed script, invoked through the
  Build_System, that downloads the Pristine_Source, verifies its checksum,
  unpacks it into the Work_Tree, applies the Patch_File, builds the
  Patched_Compiler into `build/toolchain`, and verifies the Native_Float_Flag.
- **Pristine_Source**: the official, unmodified GnuCOBOL 3.2 release source
  tarball.
- **Source_Checksum**: the SHA-256 of the Pristine_Source, pinned and committed
  under the Toolchain_Dir, against which a fresh download is verified.
- **Work_Tree**: the directory `toolchain/work/` into which the Pristine_Source
  is unpacked and edited; git-ignored, and under the workspace rather than under
  `build/` or a temporary directory.
- **Toolchain_Dir**: the committed directory `toolchain/` holding the Patch_File,
  the Patch_Readme, the Source_Checksum, and the Toolchain_Build_Script.
- **Build_System**: the top-level `Makefile`, the single entry point for every
  build and test step.
- **Differential_Test**: the test that compiles one float-exercising COBOL
  program with the Patched_Compiler (Native_Float_Flag on) and with the
  Stock_Compiler, runs both, and compares their numeric outputs.
- **Codegen_Audit**: the test that inspects generated C to confirm the flag-off
  byte-for-byte invariance and that excluded statements stay on the Decimal_Path
  when the Native_Float_Flag is on.
- **Microbenchmark**: the test that times the Float_Hot_Path built by the
  Patched_Compiler (Native_Float_Flag on) against the same program built by the
  Stock_Compiler and reports the Speedup.
- **Float_Hot_Path**: the float-heavy COBOL program the Microbenchmark times,
  representative of the per-token scalar float math of the `cobol/` runtime,
  including at least one Covered_Intrinsic (`FUNCTION EXP`) component so the
  Speedup reflects the runtime's real per-token transcendental math as well as
  its pure arithmetic.
- **Agreement_Tolerance**: the maximum permitted difference between a
  Patched_Compiler output value and the corresponding Stock_Compiler output
  value in the Differential_Test, applied per value by kind: a value produced by
  a pure-arithmetic Covered_Statement uses the Arithmetic_Tolerance; a value that
  flows through a Covered_Intrinsic uses the Intrinsic_Tolerance.
- **Arithmetic_Tolerance**: the absolute agreement bound `1e-12` for a value a
  pure-arithmetic Covered_Statement produces, unchanged from its
  version-controlled value.
- **Intrinsic_Tolerance**: the combined absolute/relative agreement bound for a
  value that flows through a Covered_Intrinsic, satisfied when
  `|native - decimal| <= max(1e-12, 1e-9 * max(|native|, |decimal|))`. Rationale:
  a libm `double` `exp` and the GMP-decimal `exp` of the same double agree only
  to about 1 ULP of the result, whose absolute size scales with magnitude
  (`exp(30) ~ 1e13`, 1 ULP ~ `1e-3`), so a pure `1e-12` absolute bound is wrong
  for transcendentals while `1e-9` relative is far tighter than any model
  tolerance and still proves no change beyond rounding.
- **Speedup**: for the Float_Hot_Path, the Stock_Compiler wall-clock runtime
  divided by the Patched_Compiler wall-clock runtime.
- **Speedup_Threshold**: the minimum Speedup the Microbenchmark requires to
  pass, `20`.
- **Test_Suite**: the full `make test` aggregate target.
- **Runtime_Binary**: `build/cobotron`, the COBOTRON inference executable.
- **Acceptance_Prompt**: the fixed user question "What is the capital of
  Poland?" run greedily to a generation stop id.
- **Acceptance_Fixture**: `tests/fixtures/acceptance.json`, pinning the greedy
  `answer_ids` `[791, 6864, 315, 28702, 374, 73276, 13]`.
- **Success_Exit_Code**: process exit code 0.
- **Failure_Exit_Code**: a non-zero process exit code.

## Requirements

### Requirement 1: Acquire and verify the pristine compiler source

**User Story:** As a maintainer, I want the patched compiler built from a verified pristine GnuCOBOL 3.2 release, so that the toolchain is reproducible and cannot drift onto an unknown source.

#### Acceptance Criteria

1. THE Toolchain_Build_Script SHALL download the Pristine_Source, the official GnuCOBOL 3.2 release source tarball.
2. WHEN the Pristine_Source is downloaded, THE Toolchain_Build_Script SHALL compute its SHA-256 and compare the computed value with the pinned Source_Checksum.
3. IF the computed SHA-256 differs from the pinned Source_Checksum, THEN THE Toolchain_Build_Script SHALL write a diagnostic naming both the computed value and the pinned Source_Checksum and SHALL terminate with the Failure_Exit_Code without unpacking or building.
4. IF the Pristine_Source cannot be retrieved, THEN THE Toolchain_Build_Script SHALL write a diagnostic indicating the download failure and SHALL terminate with the Failure_Exit_Code without computing the SHA-256, unpacking, or building.
5. WHEN the computed SHA-256 matches the pinned Source_Checksum, THE Toolchain_Build_Script SHALL proceed to unpack the Pristine_Source into the Work_Tree.
6. THE Source_Checksum SHALL be committed under the Toolchain_Dir so the pinned value is version-controlled.
7. THE Toolchain_Build_Script SHALL be invoked through a Build_System target.

### Requirement 2: Contain the compiler work tree and build output

**User Story:** As a maintainer, I want the unpacked compiler source and its build output kept out of version control and in a readable location, so that the repository stays clean and the source remains inspectable.

#### Acceptance Criteria

1. WHEN the Toolchain_Build_Script unpacks the Pristine_Source, THE Toolchain_Build_Script SHALL unpack it into the Work_Tree at `toolchain/work/`.
2. THE Work_Tree SHALL reside under `toolchain/work/`, outside `build/` and outside any temporary directory, so the compiler source files remain readable under the workspace.
3. THE Toolchain_Build_Script SHALL build the Patched_Compiler so that the Patched_Compiler `cobc` executable resides under `build/toolchain`.
4. THE repository SHALL git-ignore the Work_Tree `toolchain/work/` and the build output `build/toolchain` without git-ignoring the Patch_File, the Patch_Readme, the Source_Checksum, or the Toolchain_Build_Script, so that neither the Work_Tree nor the build output is committed while those Toolchain_Dir files remain tracked.
5. THE Patch_File, the Patch_Readme, the Source_Checksum, and the Toolchain_Build_Script SHALL reside under the Toolchain_Dir `toolchain/` and SHALL be committed.
6. IF the Work_Tree already contains files when the Toolchain_Build_Script begins unpacking the Pristine_Source, THEN THE Toolchain_Build_Script SHALL remove those files before unpacking, so that the unpacked source matches the Pristine_Source exactly.

### Requirement 3: Deliver the patch as one documented, GPL-licensed file

**User Story:** As a maintainer, I want the compiler change delivered as a single documented patch, so that the modification is auditable, contained, and license-compliant.

#### Acceptance Criteria

1. THE Native_Float_Patch SHALL be delivered as exactly one Patch_File under the Toolchain_Dir.
2. THE Patch_File SHALL modify only compiler source files that already exist in the Pristine_Source.
3. THE Patch_File SHALL add no new compiler source file to the Pristine_Source.
4. WHEN the Toolchain_Build_Script applies the Patch_File to the Pristine_Source, THE Patch_File SHALL apply with every hunk accepted and no rejected or failed hunk.
5. THE Patch_Readme SHALL describe the behavior the Native_Float_Patch adds, naming the Native_Float_Flag, the Covered_Statement conditions under which the Patched_Compiler emits the Native_Path in place of the Decimal_Path, and the Covered_Intrinsic functions (`FUNCTION EXP`, `FUNCTION SQRT`, `FUNCTION SIN`, `FUNCTION COS`) the Native_Path lowers to the corresponding C library calls.
6. THE Patch_Readme SHALL list exactly the compiler source files the Patch_File modifies, including every file the Patch_File modifies and excluding every file the Patch_File does not modify.
7. THE Patch_Readme SHALL document the exact semantic differences between the Native_Path and the Decimal_Path, including that the Native_Path performs IEEE-754 binary floating-point arithmetic in place of the Decimal_Path's arbitrary-precision decimal arithmetic, and that a Covered_Intrinsic is evaluated by the corresponding C library function (`exp`, `sqrt`, `sin`, `cos`) on an IEEE-754 double in place of the decimal intrinsic runtime.
8. THE Patch_Readme SHALL state that the Patch_File is licensed under GPL-3.0.

### Requirement 4: Generate native double arithmetic for covered float statements

**User Story:** As a developer, I want an opt-in flag that makes `cobc` compile pure float statements to plain C `double` math, so that the COBOL float hot path runs without the decimal runtime.

#### Acceptance Criteria

1. THE Patched_Compiler SHALL provide the Native_Float_Flag, which is absent by default.
2. WHEN the Native_Float_Flag is set and a statement is a Covered_Statement, THE Patched_Compiler SHALL emit the Native_Path for that statement, performing the statement's arithmetic and comparison in IEEE-754 binary double-precision floating point.
3. THE Patched_Compiler SHALL treat as a Covered_Statement a `COMPUTE`, `ADD`, `SUBTRACT`, `MULTIPLY`, `DIVIDE`, or numeric comparison whose target is an Eligible_Operand, whose every operand is either an Eligible_Operand or a Covered_Intrinsic reference whose single argument is composed only of Eligible_Operands, and which carries no `ROUNDED` phrase, no `ON SIZE ERROR` phrase, and no reference modification.
4. THE Patched_Compiler SHALL treat as an Eligible_Operand a `COMP-1` item, a `COMP-2` item, a numeric literal, or the figurative constant `ZERO`.
5. WHEN the Patched_Compiler emits the Native_Path for a Covered_Statement that reads a `COMP-1` operand, THE Patched_Compiler SHALL widen that operand to C `double` for the computation.
6. WHEN the Patched_Compiler emits the Native_Path for a Covered_Statement that stores into a `COMP-1` target, THE Patched_Compiler SHALL narrow the computed `double` result to C `float` exactly once, at the store.
7. WHEN the Patched_Compiler emits the Native_Path for a Covered_Statement that stores into a `COMP-2` target, THE Patched_Compiler SHALL store the computed `double` result into that target directly, without narrowing to `float`.
8. WHEN the Patched_Compiler emits the Native_Path for a Covered_Statement that is a numeric comparison, THE Patched_Compiler SHALL evaluate the comparison with C `double` comparison operators and SHALL yield the resulting truth value to the enclosing conditional.
9. WHEN the Native_Float_Flag is set and a Covered_Statement operand is a Covered_Intrinsic reference whose single argument is composed only of Eligible_Operands, THE Patched_Compiler SHALL emit the Native_Path for that reference by evaluating the argument in IEEE-754 binary double-precision floating point and calling the corresponding C library function (`exp` for `FUNCTION EXP`, `sqrt` for `FUNCTION SQRT`, `sin` for `FUNCTION SIN`, `cos` for `FUNCTION COS`).
10. THE Patched_Compiler SHALL treat a statement containing a Covered_Intrinsic reference as a Covered_Statement only while the statement carries no `ROUNDED` phrase, no `ON SIZE ERROR` phrase, and no reference modification.

### Requirement 5: Keep excluded statements on the decimal path

**User Story:** As a developer, I want statements that rely on decimal semantics to stay on the decimal path even with the flag on, so that rounding and size-error behavior is unchanged.

#### Acceptance Criteria

1. WHERE the Native_Float_Flag is set, IF a statement carries a `ROUNDED` phrase, THEN THE Patched_Compiler SHALL emit the Decimal_Path for that statement.
2. WHERE the Native_Float_Flag is set, IF a statement carries an `ON SIZE ERROR` phrase, THEN THE Patched_Compiler SHALL emit the Decimal_Path for that statement.
3. WHERE the Native_Float_Flag is set, IF a statement applies reference modification to its target or to any operand, THEN THE Patched_Compiler SHALL emit the Decimal_Path for that statement.
4. WHERE the Native_Float_Flag is set, IF a statement has a target or an operand that is not an Eligible_Operand, THEN THE Patched_Compiler SHALL emit the Decimal_Path for that statement.
5. WHERE the Native_Float_Flag is set, IF a statement contains an exponentiation operation (the `**` operator), THEN THE Patched_Compiler SHALL emit the Decimal_Path for that statement, regardless of whether its operands are otherwise Eligible_Operands.
6. WHERE the Native_Float_Flag is set, IF a statement contains an intrinsic function reference that is not a Covered_Intrinsic, THEN THE Patched_Compiler SHALL emit the Decimal_Path for that statement, regardless of whether the function's arguments or the receiving target are otherwise Eligible_Operands; a reference to a Covered_Intrinsic whose argument is composed only of Eligible_Operands remains eligible for the Native_Path per Requirement 4.

### Requirement 6: Preserve stock code generation when the flag is off

**User Story:** As a maintainer, I want the patch to change nothing unless the flag is on, so that the default toolchain behavior is provably unchanged.

#### Acceptance Criteria

1. WHEN the Patched_Compiler translates a COBOL source to C with the Native_Float_Flag absent, THE Patched_Compiler SHALL emit generated C that is byte-for-byte identical to the generated C the Reference_Compiler emits for that same COBOL source compiled with the same `cobc` command-line options aside from the Native_Float_Flag.
2. THE Reference_Compiler SHALL be a build of the Pristine_Source produced from the same Pristine_Source and the same build configuration as the Patched_Compiler, differing only in that the Native_Float_Patch is not applied.
3. THE byte-for-byte identity between the Native_Float_Flag-absent Patched_Compiler output and the Reference_Compiler output SHALL hold for every COBOL source that both the Patched_Compiler and the Reference_Compiler accept.

### Requirement 7: Optional native integer arithmetic for COMP-5 (stretch)

**User Story:** As a developer, I want simple integer arithmetic on `COMP-5` subscripts and counters to use native `int64` as well, so that loop and index math also avoids the decimal runtime, provided the change stays small.

#### Acceptance Criteria

1. WHERE the Native_Float_Patch implements the optional Integer_Native_Path, WHEN the Native_Float_Flag is set and a statement is an `ADD`, `SUBTRACT`, or `MULTIPLY` whose target and every operand is a 4-byte or 8-byte signed `COMP-5` item and which carries no `ROUNDED` phrase, no `ON SIZE ERROR` phrase, and no reference modification, THE Patched_Compiler SHALL emit the Integer_Native_Path for that statement.
2. WHERE the Native_Float_Patch implements the optional Integer_Native_Path, IF the Native_Float_Flag is set and a statement is a `DIVIDE`, or is an `ADD`, `SUBTRACT`, or `MULTIPLY` whose target or any operand is not a 4-byte or 8-byte signed `COMP-5` item, or which carries a `ROUNDED` phrase, an `ON SIZE ERROR` phrase, or reference modification, THEN THE Patched_Compiler SHALL emit the Decimal_Path for that statement.
3. WHERE the Native_Float_Patch implements the optional Integer_Native_Path, WHEN the Native_Float_Flag is absent, THE Patched_Compiler SHALL keep the Integer_Native_Path subject to the flag-off byte-for-byte invariance of Requirement 6, emitting generated C that is byte-for-byte identical to the Reference_Compiler generated C for the same COBOL source.

### Requirement 8: Integrate the patched compiler into the build system

**User Story:** As a developer, I want the build to use the patched compiler when it is present and to fall back to the stock compiler on demand, so that both toolchains are easy to select.

#### Acceptance Criteria

1. WHERE a Patched_Compiler executable is present at `build/toolchain` and the developer has not overridden `COBC`, THE Build_System SHALL compile COBOL sources with the Patched_Compiler.
2. IF no Patched_Compiler executable is present at `build/toolchain` and the developer has not overridden `COBC`, THEN THE Build_System SHALL compile COBOL sources with the Stock_Compiler and without the Native_Float_Flag.
3. WHERE the Build_System compiles with the Patched_Compiler, THE Build_System SHALL pass the Native_Float_Flag to the Patched_Compiler.
4. WHERE the Build_System compiles with the Patched_Compiler, THE Build_System SHALL set a runtime library search path (rpath) in the produced binaries to the Patched_Compiler's `libcob`.
5. WHEN a developer sets `COBC` to `cobc`, THE Build_System SHALL compile with the Stock_Compiler, without the Native_Float_Flag, and without setting the Patched_Compiler's `libcob` rpath, even when the Patched_Compiler is present at `build/toolchain`.
6. WHEN the Toolchain_Build_Script finishes building the Patched_Compiler, THE Toolchain_Build_Script SHALL verify that the Patched_Compiler accepts the Native_Float_Flag.
7. IF the Patched_Compiler rejects the Native_Float_Flag during that verification, THEN THE Toolchain_Build_Script SHALL terminate with the Failure_Exit_Code.

### Requirement 9: Prove the native path agrees numerically with the decimal path

**User Story:** As a developer, I want the native float path proven to agree numerically with the decimal path, so that switching paths does not change results beyond rounding.

#### Acceptance Criteria

1. THE Differential_Test SHALL compile one float-exercising COBOL program, containing at least one Covered_Statement whose arithmetic the Native_Float_Flag routes onto the Native_Path, with the Patched_Compiler and the Native_Float_Flag and separately with the Stock_Compiler.
2. IF compilation of the float-exercising COBOL program with either the Patched_Compiler or the Stock_Compiler fails, THEN THE Differential_Test SHALL report a failure that names the failed compilation and SHALL terminate with the Failure_Exit_Code without comparing outputs.
3. IF either build terminates with a non-zero exit code when run, THEN THE Differential_Test SHALL report a failure that names the failed build and SHALL terminate with the Failure_Exit_Code without comparing outputs.
4. WHEN both builds compile and run to completion with the Success_Exit_Code, THE Differential_Test SHALL compare the numeric outputs of the two builds in order, value by value.
5. THE Differential_Test SHALL report a pass and terminate with the Success_Exit_Code only when the two builds produce the same number of output values, every corresponding pair of values produced by a pure-arithmetic Covered_Statement differs by at most the Arithmetic_Tolerance of `1e-12`, and every corresponding pair of values that flows through a Covered_Intrinsic satisfies the Intrinsic_Tolerance `|native - decimal| <= max(1e-12, 1e-9 * max(|native|, |decimal|))`.
6. IF the two builds produce a different number of output values, or any corresponding pair of pure-arithmetic values differs by more than the Arithmetic_Tolerance, or any corresponding pair of Covered_Intrinsic values fails the Intrinsic_Tolerance, THEN THE Differential_Test SHALL report a failure that identifies the differing value or the count mismatch and SHALL terminate with the Failure_Exit_Code.
7. THE Differential_Test SHALL be invoked through a Build_System target.
8. WHERE the Differential_Test exercises a numeric comparison, THE Differential_Test SHALL constrain each pair of comparison operands so that the two operands are either exactly equal or separated by more than the Stock_Compiler decimal comparison's resolution (approximately `1e-7` relative), because the Native_Path performs a finer IEEE-754 comparison than the Stock_Compiler's approximately seven-significant-digit decimal comparison, and the test does not assert agreement at sub-resolution adjacent-double operand pairs.

### Requirement 10: Audit the generated C

**User Story:** As a maintainer, I want an automated check of the generated C, so that the flag-off invariance and the decimal-path exclusions are verified mechanically rather than by eye.

#### Acceptance Criteria

1. THE Codegen_Audit SHALL translate each program in its corpus to C with the Patched_Compiler with the Native_Float_Flag absent and with the Reference_Compiler, and SHALL report a pass for that program only when the two generated C outputs are byte-for-byte identical with zero differing bytes.
2. WHEN the Native_Float_Flag is set, THE Codegen_Audit SHALL confirm that a statement carrying `ROUNDED` compiles to the Decimal_Path.
3. WHEN the Native_Float_Flag is set, THE Codegen_Audit SHALL confirm that a statement carrying `ON SIZE ERROR` compiles to the Decimal_Path.
4. IF an audited excluded statement compiles to the Native_Path, or an audited Covered_Statement compiles to the Decimal_Path, THEN THE Codegen_Audit SHALL report a failure that identifies the offending statement and SHALL terminate with the Failure_Exit_Code.
5. THE Codegen_Audit SHALL be invoked through a Build_System target and SHALL terminate with the Success_Exit_Code only when every program in its corpus passes both the Native_Float_Flag-absent byte-for-byte comparison and every Native_Float_Flag-set path check.
6. THE Codegen_Audit corpus SHALL contain at least one COBOL program with a Covered_Statement, at least one program with a statement carrying a `ROUNDED` phrase, at least one program with a statement carrying an `ON SIZE ERROR` phrase, at least one program with a statement applying reference modification to an operand, at least one program with a statement having an operand that is not an Eligible_Operand, at least one program with a statement using the exponentiation operator (`**`), at least one program with a statement referencing a Covered_Intrinsic (`FUNCTION EXP`), and at least one program with a statement referencing an intrinsic function that is not a Covered_Intrinsic (`FUNCTION LOG`).
7. WHEN the Native_Float_Flag is set, THE Codegen_Audit SHALL confirm that a Covered_Statement in its corpus compiles to the Native_Path.
8. WHEN the Native_Float_Flag is set, THE Codegen_Audit SHALL confirm that a statement applying reference modification to an operand compiles to the Decimal_Path and that a statement having an operand that is not an Eligible_Operand compiles to the Decimal_Path.
9. WHEN the Native_Float_Flag is set, THE Codegen_Audit SHALL confirm that a statement using the exponentiation operator (`**`) compiles to the Decimal_Path and that a statement referencing an intrinsic function that is not a Covered_Intrinsic (`FUNCTION LOG`) compiles to the Decimal_Path.
10. WHEN the Native_Float_Flag is set, THE Codegen_Audit SHALL confirm that a statement referencing a Covered_Intrinsic (`FUNCTION EXP`) compiles to the Native_Path, emitting a direct C library call (`exp`) with no `cob_decimal_*` call and no `cob_intr_*` call for that statement.

### Requirement 11: Demonstrate the speedup on the float hot path

**User Story:** As a developer, I want evidence that the flag actually speeds up the float hot path, so that the goal of removing the decimal overhead is demonstrated, not assumed.

#### Acceptance Criteria

1. THE Microbenchmark SHALL execute at least 5 timed runs of the Float_Hot_Path compiled by the Patched_Compiler with the Native_Float_Flag and at least 5 timed runs of the identical Float_Hot_Path workload compiled by the Stock_Compiler, after discarding one warm-up run of each build before timing.
2. THE Microbenchmark SHALL time both builds on the same machine with the same Float_Hot_Path workload and the same environment variable settings, so that the Speedup reflects only the difference between the Patched_Compiler and the Stock_Compiler.
3. THE Microbenchmark SHALL compute the Patched_Compiler runtime and the Stock_Compiler runtime each as the median wall-clock duration of that build's timed runs, and SHALL compute the Speedup as the Stock_Compiler runtime divided by the Patched_Compiler runtime for the Float_Hot_Path.
4. WHEN the Speedup is at least the Speedup_Threshold of `20`, THE Microbenchmark SHALL report a pass and SHALL terminate with the Success_Exit_Code.
5. IF the Speedup is below the Speedup_Threshold of `20`, THEN THE Microbenchmark SHALL report a failure that states the measured Speedup and SHALL terminate with the Failure_Exit_Code.
6. THE Microbenchmark SHALL be invoked through a Build_System target.
7. THE Float_Hot_Path workload SHALL include at least one Covered_Intrinsic (`FUNCTION EXP`) component, so the Speedup reflects the runtime's real per-token transcendental math as well as its pure arithmetic.

### Requirement 12: Keep every existing check green under both compilers

**User Story:** As a maintainer, I want the whole test suite to pass under both compilers with every tolerance unchanged, so that the patch is adopted without weakening any correctness check.

#### Acceptance Criteria

1. WHEN the Test_Suite runs with COBOL sources built by the Patched_Compiler, THE Test_Suite SHALL complete with the Success_Exit_Code.
2. WHEN the Test_Suite runs with `COBC` set to `cobc`, THE Test_Suite SHALL complete with the Success_Exit_Code.
3. THE Native_Float_Patch SHALL leave every existing numeric tolerance in the repository no wider than its version-controlled value and SHALL leave every committed fixture file byte-for-byte identical to its version-controlled content.
4. WHEN the Runtime_Binary built by the Patched_Compiler runs the Acceptance_Prompt greedily to the generation stop id, THE Runtime_Binary SHALL emit exactly the Acceptance_Fixture `answer_ids` `[791, 6864, 315, 28702, 374, 73276, 13]` in that order.
5. IF the Runtime_Binary built by the Patched_Compiler emits, for the Acceptance_Prompt, any id that differs from the corresponding Acceptance_Fixture `answer_ids` value or emits a different count of ids, THEN THE Test_Suite SHALL report the first differing position and complete with the Failure_Exit_Code.
6. IF any check in the Test_Suite does not pass under the Patched_Compiler or under the Stock_Compiler, THEN THE Test_Suite SHALL report the failing check and complete with the Failure_Exit_Code.
