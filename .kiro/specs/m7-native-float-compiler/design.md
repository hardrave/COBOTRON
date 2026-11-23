# Design Document

## Overview

M7b removes the float bottleneck M7a measured. The bottleneck is not COBOTRON's
COBOL and not OpenBLAS; it is how `cobc` lowers float arithmetic. The project
rule is "no C source of our own and keep COBOL doing the model work", so the fix
is not to rewrite the hot loops but to change the one tool that turns them into
slow C: the GnuCOBOL compiler, which is GPL and ships its source.

This design adds an opt-in `cobc` flag, `-fnative-float`, that makes the
compiler emit plain C `double`/`float` arithmetic for statements whose target
and every operand is a binary float (`COMP-1`/`COMP-2`), a numeric literal, or
`ZERO`, with no rounding, size-error, or reference-modification complications.
Every other statement, and every statement when the flag is off, keeps the exact
stock lowering. The deliverable is one GPL-3.0 patch to GnuCOBOL 3.2, a build
script that reproduces the patched compiler from a checksum-verified pristine
release, a `Makefile` integration, and three tests (differential numeric,
generated-C audit, microbenchmark).

### What the investigation established (evidence, not assumption)

This design was written after building the actual GnuCOBOL 3.2 source. The facts
below are confirmed, not inferred:

- **The pristine source.** `gnucobol-3.2.tar.xz` from SourceForge
  (`https://downloads.sourceforge.net/project/gnucobol/gnucobol/3.2/gnucobol-3.2.tar.xz`),
  2 902 828 bytes, SHA-256
  `3bb48af46ced4779facf41fdc2ee60e4ccb86eaa99d010b36685315df39c2ee2`. It
  unpacks to `gnucobol-3.2/`, reports `cobc (GnuCOBOL) 3.2.0`, and builds with
  `./configure --prefix=… && make && make install`. The build dependencies it
  needs are already present on this host (`libgmp-dev`, `libdb-dev`,
  `libncurses-dev`, `libxml2-dev`, plus `gcc`, `make`, `autoconf`, `bison`,
  `flex`).

- **The lowering M7a reported is reproduced on 3.2.** A five-line program with
  `COMPUTE Z = X * Y + 1` over `COMP-2` fields, run through the freshly built
  `cobc -C`, produces exactly:

  ```c
  /* Line: 11        : COMPUTE            : probe.cob */
  cob_decimal_set_field (d_0, &f_17);
  cob_decimal_set_field (d_1, &f_18);
  cob_decimal_mul (d_0, d_1);
  cob_decimal_add (d_0, dc_1);
  cob_decimal_get_field (d_0, &f_19, 0);
  ```

  Each `cob_decimal_*` is a GMP arbitrary-precision decimal call — the ~0.7 µs/op
  cost M7a attributed to the decimal runtime.

- **A float `MOVE` needs no patch.** A probe run of the freshly built
  `cobc -C` shows a same-usage float `MOVE` is already native: `MOVE D1 TO D2`
  (COMP-2 → COMP-2) emits `memcpy (b_18, b_17, 8);` and `MOVE S1 TO S2`
  (COMP-1 → COMP-1) emits `memcpy (b_20, b_19, 4);` — a direct byte copy with no
  `cob_move`/`cob_decimal_*` call. A cross-usage or literal-to-float `MOVE`
  does use the runtime: `MOVE D1 TO S2` (COMP-2 → COMP-1, narrowing) and
  `MOVE S1 TO D2` (COMP-1 → COMP-2, widening) each emit `cob_move (…)`, and
  `MOVE 1.5 TO D2` (literal → COMP-2) emits
  `cob_move ((cob_field *)&c_1, &f_18);`. Because the same-usage copy is already
  fast and the cross-usage/literal cases are type conversions rather than the
  arithmetic hot path, `MOVE` is excluded from the covered set and the patch
  touches only the arithmetic (`cb_emit_arithmetic`) and comparison
  (`cb_build_cond_default`) sites.

- **Where the decision is made.** In `cobc/typeck.c`, `cb_emit_arithmetic()`
  (the single entry for `COMPUTE`/`ADD`/`SUBTRACT`/`MULTIPLY`/`DIVIDE`) routes a
  `COMPUTE` and any expression containing a binary operator to
  `build_decimal_assign()`, which calls `decimal_expand()`/`decimal_compute()`/
  `decimal_assign()` to build the `cob_decimal_*` funcall chain above. Numeric
  comparisons are built in `cb_build_cond_default()` (same file), which for two
  numeric operands returns a `cob_cmp`/`cob_build_optim_cond` funcall whose
  integer sign the enclosing `IF` compares against zero.

- **Where C is emitted, and the mechanism to reuse.** `cobc/codegen.c` emits a
  funcall tree. Funcalls whose name begins with `$` are handled by
  `output_funcall_typed()`, which emits **inline C** using `output_data()` to
  print a field's byte address (including array subscripts). For example the
  existing `$F` ("move one character") emits `*(a) = *(b)` directly, no runtime
  call. `output_data()` already renders a subscripted element such as
  `RN-IN-EL (RN-I)` as a byte-address expression like
  `b_12 + 4 * ((*(int *)(b_8)) - 1)`. The native path is a new `$`-typed funcall
  that follows this established pattern.

- **How a field's type and bytes are known at codegen.** Each field carries a
  `usage` (`CB_USAGE_FLOAT` = `COMP-1`/C `float`, `CB_USAGE_DOUBLE` = `COMP-2`/C
  `double`, `CB_USAGE_COMP_5` = native-endian C int) and an `id`; `output_data()`
  prints its base buffer `b_<id>` (`CB_PREFIX_BASE` is `"b_"`). GnuCOBOL's own
  generated initialization already accesses a `COMP-2` field's bytes natively:
  `{double temp = 0.0; memcpy (b_19, &temp, sizeof(temp));}`.

- **How a flag is registered.** `cobc/flag.def` is an X-macro table. One line,
  `CB_FLAG (cb_flag_native_float, 1, "native-float", …)`, expands (through the
  existing `#include "flag.def"` blocks in `cobc.h` and `cobc.c`) into: the
  `extern int cb_flag_native_float;` declaration, the definition
  `int cb_flag_native_float = 0;` (**off by default — opt-in**), and the getopt
  long-options entries for `-fnative-float` (sets it to 1) and
  `-fno-native-float` (sets it to 0). No hand-written option-parsing case is
  needed; getopt writes the variable directly. *(A GnuCOBOL `-f` flag is a
  compiler switch, like gcc's; "opt-in, absent by default" simply means the
  backing integer starts at 0.)*

- **The libcob version gap is real.** The patched compiler is 3.2 and links
  `libcob.so.4` (installed `libcob.so.4.2.0`); the system compiler is 3.1.2 with
  a different `libcob`. A program the fresh `cobc` translated fails to compile
  against the system `libcob.h` (`cob_module has no member 'gc_version'`). After
  `make install --prefix=build/toolchain`, the installed `cobc` uses its own 3.2
  headers, and a produced binary runs correctly when linked with an rpath to
  `build/toolchain/lib`: `cobc -x -free -Q "-Wl,-rpath,build/toolchain/lib"`
  compiled and ran the probe (printed `7`), and `ldd` confirmed it bound
  `build/toolchain/lib/libcob.so.4`. *(`-Q <arg>` passes `<arg>` straight to the
  linker; `cobc` rejects a bare `-Wl,...`.)*

- **Reproducible provenance.** `cobc` honors `SOURCE_DATE_EPOCH` for the
  generated-C "Generated at" timestamp. Two header comment lines still differ
  between the patched and reference compilers for reasons unrelated to the
  patch: "GnuCOBOL build date" (each compiler's own build wall-clock) and
  "Compile command" (the `cobc` path in argv[0]). These are comments, not
  translated code; the audit masks exactly those lines (see Testing Strategy).

### Scope

In scope: the flag, its eligibility test, native code generation for `COMPUTE`,
`ADD`, `SUBTRACT`, `MULTIPLY`, `DIVIDE` and numeric comparison over
float operands, the native lowering of the four Covered_Intrinsics
(`FUNCTION EXP`, `FUNCTION SQRT`, `FUNCTION SIN`, `FUNCTION COS`) to the C
library `exp`/`sqrt`/`sin`/`cos`, the flag-off byte-identity guarantee, the
optional `COMP-5` int64 path, the toolchain build script, the `Makefile`
integration, and the three tests. The patch modifies exactly three pre-existing
compiler files — `cobc/flag.def` (the flag), `cobc/typeck.c` (eligibility,
including the Covered_Intrinsic admission), and `cobc/codegen.c` (native
emission, including the `exp`/`sqrt`/`sin`/`cos` calls) — and adds no new file.
A float `MOVE` is deliberately not covered: stock `cobc` already
compiles a same-usage float `MOVE` (COMP-2→COMP-2, COMP-1→COMP-1) to a direct
`memcpy`, and a cross-usage or literal-to-float `MOVE` uses the `cob_move`
runtime but is a type conversion rather than arithmetic, so it stays on the
stock path (an in-loop conversion that matters is already handled inside a
COMPUTE by widen-on-read/narrow-on-store). Out of scope: any change to a
`cobol/` program's algorithm or numeric output; M8/M9 work. No COBOTRON `.cob`
source changes are required by this milestone — the speedup comes entirely from
how `cobc` lowers the existing statements.

### Why this is safe for the model math

Each hot statement stays a separate COBOL statement with its declared target, so
every float32 rounding point the runtime deliberately places (storing an
intermediate through a `COMP-1`, as `rmsnorm.cob`, `rope.cob`, and `ffn.cob` do)
is preserved: the native path narrows to `float` exactly once, at the store.
The four transcendental intrinsics the runtime leans on each hot token —
`FUNCTION EXP` (FFN SiLU and attention softmax), `FUNCTION SQRT` (RMSNorm), and
`FUNCTION SIN`/`FUNCTION COS` (RoPE precompute) — now go native under the flag:
`rmsnorm.cob`'s `COMPUTE RN-GAIN = 1 / FUNCTION SQRT (…)` and `ffn.cob`'s
`COMPUTE FN-EXP = FUNCTION EXP (FN-NEG)` lower to the C library `sqrt`/`exp` on
an IEEE-754 double, because EXP/SQRT/SIN/COS are Covered_Intrinsics whose single
argument is built only from float operands. Any statement with a non-covered
intrinsic, `**`, `ROUNDED`, `ON SIZE ERROR`, or reference modification still
stays on the decimal path by construction. The acceptance ids are the final
gate.

## Architecture

Two build-time artifacts and one compile-time decision tree. The
Toolchain_Build_Script produces the Patched_Compiler (and, for the audit, the
Reference_Compiler); the `Makefile` uses the Patched_Compiler to build
`build/cobotron` and the test binaries; and inside the Patched_Compiler the new
eligibility test routes each statement to the native or the decimal path.

```mermaid
flowchart TD
    subgraph BUILD [toolchain build - make toolchain]
        DL["download gnucobol-3.2.tar.xz"] --> SUM{sha256 ==\npinned?}
        SUM -- no --> FAIL([diagnostic, exit non-zero])
        SUM -- yes --> UNP["wipe + unpack into toolchain/work/"]
        UNP --> PAT["apply toolchain/native-float.patch"]
        PAT --> CFG["configure --prefix=build/toolchain\nmake && make install"]
        CFG --> VF{cobc accepts\n-fnative-float?}
        VF -- no --> FAIL
        VF -- yes --> OK([build/toolchain/bin/cobc ready])
    end
    subgraph COMPILE [cobc -fnative-float on each statement]
        ST["statement: COMPUTE/ADD/SUB/\nMUL/DIV/compare"] --> EL{flag on AND\nCovered_Statement?}
        EL -- no --> DEC["Decimal_Path\ncob_decimal_* / cob_cmp\n(stock, untouched)"]
        EL -- yes --> NAT["Native_Path\ninline C double/float\nno cob_decimal_*"]
    end
    OK -.Makefile uses patched cobc + rpath.-> COMPILE
```

### The flag-off invariance is structural

Every change the patch makes to `typeck.c` and `codegen.c` sits behind a guard
of the shape:

```c
if (cb_flag_native_float && native_float_eligible (vars, op, val)) {
    /* new: build the native typed funcall */
} else {
    /* original stock code, moved verbatim, not edited */
}
```

When `cb_flag_native_float` is 0 the `else` branch runs the stock code path
unchanged, so the generated C is byte-for-byte what an unpatched 3.2 compiler
emits. This is the mechanism behind Requirements 6 and 10.1.

### Components added or changed

| Artifact | Location | Role |
| --- | --- | --- |
| Patch_File | `toolchain/native-float.patch` | the one GPL-3.0 patch to 3.2 |
| Patch_Readme | `toolchain/native-float.README.md` | what it does, files changed, semantics, license |
| Source_Checksum | `toolchain/gnucobol-3.2.sha256` | pinned SHA-256 of the tarball |
| Toolchain_Build_Script | `toolchain/build-toolchain.sh` | download → verify → unpack → patch → build → verify flag |
| Work_Tree | `toolchain/work/` (git-ignored) | unpacked, editable source |
| Patched_Compiler | `build/toolchain/bin/cobc` (git-ignored) | the compiler the build uses |
| Reference_Compiler | `build/toolchain-ref/bin/cobc` (git-ignored) | pristine build, audit baseline |
| Makefile integration | `Makefile` | select patched cobc, pass flag + rpath |
| Differential_Test | `tests/toolchain/` + `make test-native-diff` | numeric agreement ≤ 1e-12 |
| Codegen_Audit | `tests/toolchain/` + `make test-native-codegen` | flag-off identity + exclusions |
| Microbenchmark | `tests/toolchain/` + `make bench-native` | Speedup ≥ 20 |

## Components and Interfaces

### 1. The flag: `-fnative-float`

Added as a single line in `cobc/flag.def` among the other `CB_FLAG` entries:

```c
CB_FLAG (cb_flag_native_float, 1, "native-float",
	_("  -fnative-float        emit native C float/double arithmetic for\n"
	  "                        pure COMP-1/COMP-2 statements (no decimal runtime)"))
```

The second argument `1` means the flag shows in `cobc --help`; the X-macro
expansion in `cobc.c` initializes `cb_flag_native_float = 0`, so it is absent by
default (R4.1). `-fnative-float` enables it, `-fno-native-float` disables it.
This is the only edit to `flag.def`.

### 2. Eligibility predicate (`cobc/typeck.c`)

A new internal helper decides whether a statement is a Covered_Statement. It is
pure analysis over the already-built parse tree and allocates nothing:

```
native_float_operand_ok (x):          /* one operand */
    if x is cb_zero                         -> eligible
    if x is a numeric LITERAL               -> eligible
    if x is a REFERENCE/FIELD:
        if reference modification present (CB_REFERENCE(x)->offset != NULL) -> NOT eligible
        if CB_FIELD_PTR(x)->usage in {CB_USAGE_FLOAT, CB_USAGE_DOUBLE}      -> eligible
        else                                                                -> NOT eligible
    if x is a BINARY_OP p:
        if p->op == '^'                      -> NOT eligible   (exponentiation, R5.5)
        else -> native_float_operand_ok(p->x) AND native_float_operand_ok(p->y)
    if x is INTRINSIC (CB_TAG_INTRINSIC) i:                /* FUNCTION reference */
        if i's function is one of EXP, SQRT, SIN, COS      (Covered_Intrinsic, R4.9)
           and i has exactly one argument a
           and native_float_operand_ok(a)   -> eligible
        else                                -> NOT eligible (non-covered FUNCTION, R5.6)
    otherwise                                 -> NOT eligible
```

Each condition is detectable exactly where the requirement needs it:

- **Operand usage** (R4.4, R5.4): `CB_FIELD_PTR(x)->usage`. Only
  `CB_USAGE_FLOAT` and `CB_USAGE_DOUBLE` qualify; `CB_USAGE_BINARY`,
  `CB_USAGE_COMP_5`, `CB_USAGE_DISPLAY`, `CB_USAGE_PACKED`, etc. do not.
- **Reference modification** (R5.3): `CB_REFERENCE(x)->offset` is non-NULL when
  the source wrote `item (a:b)`.
- **Exponentiation** (R5.5): the binary operator `'^'` in the expression tree.
- **Covered_Intrinsic** (R4.9, R5.6): a `CB_TAG_INTRINSIC` node is eligible only
  when its function is one of `FUNCTION EXP`, `FUNCTION SQRT`, `FUNCTION SIN`, or
  `FUNCTION COS` and its single argument subtree passes
  `native_float_operand_ok`; the native path lowers it to the C library `exp`,
  `sqrt`, `sin`, or `cos`. Any other `FUNCTION` reference (for example
  `FUNCTION LOG`) is not eligible and keeps the decimal path.

The statement-level predicate wraps the operand test with the remaining
conditions:

```
native_float_eligible (vars, op, val):            /* arithmetic */
    if current_statement->ex_handler  != NULL
    or current_statement->not_ex_handler != NULL   -> NOT eligible   (ON SIZE ERROR, R5.2)
    for each target t in vars:
        if CB_PURPOSE(t) denotes ROUNDED            -> NOT eligible   (R5.1)
        if not native_float_operand_ok(t)           -> NOT eligible
    if not native_float_operand_ok(val)             -> NOT eligible
    otherwise                                        -> eligible
```

- **ROUNDED** (R5.1): each target carries its rounding option as
  `CB_PURPOSE(l)` in `cb_emit_arithmetic`; a plain target has the no-round
  value (`cb_int0`), a rounded one has a non-zero round option. Eligible only
  when every target is unrounded.
- **ON SIZE ERROR** (R5.2): the `ex_handler`/`not_ex_handler` cb_trees on
  `current_statement` are non-NULL when the statement has an `ON SIZE ERROR` /
  `NOT ON SIZE ERROR` phrase.

For a numeric comparison the predicate is the same operand test applied to both
sides, with `ex_handler` not relevant (comparisons carry no SIZE ERROR); a
non-covered intrinsic, reference modification, and `**` are excluded by
`native_float_operand_ok`, while a Covered_Intrinsic with an eligible argument is
admitted.

### 3. Native arithmetic emission (`cobc/typeck.c` + `cobc/codegen.c`)

**typeck.c.** At the two existing branch points, guard the stock call:

- In `cb_emit_arithmetic()`, the two existing tails are
  `cb_emit_list (vars)` (simple `cob_add`/`cob_mul`/… path) and
  `cb_emit_list (build_decimal_assign (vars, op, x))` (decimal path). The patch
  adds, before them, `if (cb_flag_native_float && native_float_eligible (vars, op, x)) { cb_emit_list (build_native_assign (vars, op, x)); return; }`.
  `build_native_assign()` returns, for each target, one typed funcall
  `CB_BUILD_FUNCALL_3 ("$n", target, cb_int (op), val)` carrying the target, the
  statement operator (`0` for COMPUTE, `'+'/'-'/'*'/'/'` for the verbs), and the
  operand expression tree. For a verb (`op != 0`) the emitted computation is
  `target <op> val`; for COMPUTE (`op == 0`) it is `val`.

- In `cb_build_cond_default()`, before the stock `cob_cmp`/optim path, add
  `if (cb_flag_native_float && native_float_operand_ok (left) && native_float_operand_ok (right)) return CB_BUILD_FUNCALL_2 ("$k", left, right);`.
  `$k` emits the sign of `left - right` using C `double` comparison operators,
  exactly matching the integer-sign contract of `cob_cmp`, so the enclosing
  `cb_build_cond` machinery that compares the result against zero is unchanged
  (R4.8).

**codegen.c.** Add two cases to `output_funcall_typed()` (the `switch (type)`
reached when a funcall name starts with `$`), plus one recursive helper
`output_native_float_expr()`:

```
output_native_float_read (x):        /* emit a C double rvalue for operand x */
    REFERENCE/FIELD, usage COMP-2:  output "(*(double *)(" ; output_data(x) ; output "))"
    REFERENCE/FIELD, usage COMP-1:  output "((double)(*(float *)(" ; output_data(x) ; output ")))"
    LITERAL (numeric):              output the literal as a C double constant
    cb_zero:                        output "0.0"

output_native_float_expr (x):        /* recurse the operand tree */
    BINARY_OP p (op in + - * /):    output "(" ; expr(p->x) ; output " <op> " ; expr(p->y) ; output ")"
    INTRINSIC i (EXP/SQRT/SIN/COS): output "<cfn>(" ; expr(i's single argument) ; output ")"
                                     where <cfn> is exp/sqrt/sin/cos (Covered_Intrinsic, R4.9)
    otherwise:                      output_native_float_read(x)

case '$' 'n':   /* native arithmetic store */
    target = p->argv[0]; op = CB_INTEGER(p->argv[1]); val = p->argv[2];
    if target usage == COMP-1:
        output "*(float *)("; output_data(target); output ") = (float)(";
    else:  /* COMP-2 */
        output "*(double *)("; output_data(target); output ") = (double)(";
    if op == 0:                      output_native_float_expr(val);
    else:                            output "(" ; output_native_float_read(target);
                                     output " <op> " ; output_native_float_expr(val) ; output ")";
    output ")"

case '$' 'k':   /* native comparison, sign of left-right */
    output "(("; read(left); output " < "; read(right);
    output ") ? -1 : ("; read(left); output " > "; read(right); output ") ? 1 : 0)"
```

The store is a single C assignment: the right-hand side is a `double` rvalue;
`COMP-1` targets narrow to `float` exactly once in the `(float)(…)` cast at the
store (R4.6), `COMP-2` targets store the `double` directly (R4.7); `COMP-1`
operands widen to `double` on read (R4.5). `output_data()` renders subscripted
array elements, so a hot-loop statement like
`COMPUTE RN-SS = RN-SS + (RN-IN-EL (RN-I) * RN-IN-EL (RN-I))` becomes

```c
*(double *)(b_ss) = (double)(( *(double *)(b_ss) + ( (double)(*(float *)(b_in + 4*((i)-1)))
                                                   * (double)(*(float *)(b_in + 4*((i)-1))) ) ));
```

with no `cob_decimal_*` call. *(On x86-64, the only supported platform, a scalar
`double`/`float` load or store through a cast pointer is correct even when the
field is not 8-byte aligned; GnuCOBOL's own generated init relies on the same
byte-level access.)*

A Covered_Intrinsic operand emits a direct C library call: `FUNCTION EXP (X)`
over a `COMP-2` field `X` becomes `exp((*(double *)(b_x)))`, and the same for
`sqrt`/`sin`/`cos`, with the argument recursed through
`output_native_float_expr` so a compound argument such as `FUNCTION EXP (A - B)`
becomes `exp(((*(double *)(b_a)) - (*(double *)(b_b))))`. No `cob_intr_*`
(decimal intrinsic) call is emitted for that reference.

Two facts about naming `exp`/`sqrt`/`sin`/`cos` directly were settled
empirically against the built compiler in task 2.6, and they correct an
assumption in an earlier draft of this section:

- **Declaration.** The generated C does *not* already include `<math.h>`
  (`codegen.c` emits it only when a program uses the decimal runtime, and
  `libcob.h` does not pull it in), so a bare `exp(...)` would be implicitly
  declared and default to an `int` return, corrupting the result. The patch
  therefore adds a flag-guarded `#include <math.h>` to the generated C in
  `output_standard_includes` (emitted only when `-fnative-float` is on, so the
  flag-off output stays byte-for-byte the reference's). `cobc -C` output still
  shows the bare `exp(...)` call, never a `cob_intr_*`/`cob_decimal_*` call for
  the line.
- **Linking.** A new link flag **is** required, contrary to the earlier
  assumption: because the native path names `exp`/`sqrt`/`sin`/`cos` *directly*
  in the main/object C (a stock program only references `cob_intr_*` inside
  `libcob`), the object carries a direct reference to libm, which the linker's
  `--as-needed`/`--no-copy-dt-needed-entries` default does *not* satisfy from
  `libcob`'s transitive libm dependency (`-lopenblas` does not satisfy it
  either) — it fails with "DSO missing from command line". libm must appear
  explicitly on the link line as `-lm`, positioned after the referencing
  object. libm is not a new dependency (it is already present via
  libcob/glibc); the one addition is the explicit `-lm`. The `Makefile` adds it
  only on the native path, folded into the native-only `NATIVE_FLAGS` and passed
  via `-Q -lm` so `cobc` places it after the object, so the stock path and every
  non-native link are unchanged.

A numeric literal is emitted as a C floating constant built from the literal's
`data` (ASCII digits), `scale`, and `sign`: insert a decimal point `scale`
digits from the right (zero-padding when `scale` exceeds the digit count) and
prefix `-` when `sign < 0`, e.g. literal `1` (scale 0) → `1.`, literal `2.0`
(data `20`, scale 1) → `2.0`.

### 4. Optional `COMP-5` integer-native path (Requirement 7, stretch)

Reuses the same structure. `native_int_eligible()` admits an `ADD`,
`SUBTRACT`, or `MULTIPLY` (never `DIVIDE`, R7.2) whose target and every operand
is a 4- or 8-byte **signed** `CB_USAGE_COMP_5` item, with no `ROUNDED`, no
`ON SIZE ERROR`, no reference modification. When eligible and the flag is on,
`cb_emit_arithmetic` emits a `$i` typed funcall; `output_funcall_typed` case
`$i` emits `*(COB_T *)(target) = (int64_t)(…) <op> (int64_t)(…);` with
`COB_T` the target's int width, reading operands via
`(int64_t)(*(int32_t */int64_t *)(…))`. Everything else (`DIVIDE`, any non-
`COMP-5` operand, `ROUNDED`, `ON SIZE ERROR`, refmod) stays decimal (R7.2), and
with the flag off the guard's `else` keeps the stock code, so the byte-identity
of Requirement 6 covers the int path too (R7.3). This path is additive and its
absence is not a failure of the spec.

### 5. Toolchain build script (`toolchain/build-toolchain.sh`)

Invoked through the `Makefile`, never by hand (R1.7, workflow rule). It takes an
optional mode argument so one script builds both compilers:

1. **Download** the Pristine_Source into `toolchain/work/` (R1.1). If the
   download fails, write a diagnostic and exit non-zero without hashing,
   unpacking, or building (R1.4).
2. **Verify** its SHA-256 against `toolchain/gnucobol-3.2.sha256` (R1.2). On
   mismatch, print both the computed and the pinned value and exit non-zero
   without unpacking or building (R1.3).
3. **Unpack** into the Work_Tree `toolchain/work/` only on a match (R1.5, R2.1,
   R2.2). If `toolchain/work/gnucobol-3.2/` already has files, remove them
   first so the tree matches the tarball exactly (R2.6).
4. **Patch** (patched mode only): `patch -p1 < toolchain/native-float.patch`
   inside the unpacked tree; any rejected or failed hunk aborts non-zero (R3.4).
   Reference mode skips this step (R6.2).
5. **Build** `./configure --prefix=<prefix> && make && make install`, with
   `<prefix>` = `build/toolchain` for the patched compiler (R2.3) and
   `build/toolchain-ref` for the reference compiler.
6. **Verify the flag** (patched mode): run
   `build/toolchain/bin/cobc -fnative-float --version` (or a one-line
   `-fsyntax-only` compile with the flag); if the compiler rejects
   `-fnative-float`, exit non-zero (R8.6, R8.7).

The reference compiler is the same Pristine_Source and the same configure/build,
differing only in that the patch is not applied (R6.2) — the byte-identity
baseline.

### 6. Makefile integration

Follows the existing `Makefile`'s conventions (a `COBC` variable, real
prerequisites, temp-name-then-rename). The current `COBC := cobc` becomes a
detection that prefers the patched compiler:

```make
TOOLCHAIN_COBC := build/toolchain/bin/cobc
TOOLCHAIN_LIB  := build/toolchain/lib
# Default: patched compiler when built, else stock. COBC=cobc forces stock.
ifeq ($(origin COBC),undefined)
  ifneq ($(wildcard $(TOOLCHAIN_COBC)),)
    COBC         := $(TOOLCHAIN_COBC)
    NATIVE_FLAGS := -fnative-float -Q "-Wl,-rpath,$(abspath $(TOOLCHAIN_LIB))"
  else
    COBC         := cobc
    NATIVE_FLAGS :=
  endif
else
  NATIVE_FLAGS :=
endif
COBFLAGS := -x -free -fstatic-call -I cobol/copy $(NATIVE_FLAGS)
```

- Patched compiler present and `COBC` not overridden → compile with it, passing
  `-fnative-float` and the rpath (R8.1, R8.3, R8.4).
- No patched compiler and no override → stock `cobc`, no flag, no rpath (R8.2).
- `make COBC=cobc …` → stock compiler, no flag, no rpath, even if the patched
  compiler exists (R8.5).

Object-module compiles (`OBJ_COBFLAGS`, which strips `-x`) inherit
`NATIVE_FLAGS` the same way, so the per-operator `.o` files and the final
`build/cobotron` link both use the patched compiler and the rpath. A new
`.PHONY` target `toolchain` runs the build script for the patched compiler, and
`toolchain-ref` for the reference compiler; `build/toolchain/bin/cobc` is a
prerequisite of the COBOL binaries only through the detection above (its absence
silently falls back to stock, R8.2), so a normal `make test` on a machine
without the patched compiler still works on the stock one.

### 7. The three tests (`tests/toolchain/`, each a `make` target)

Each prints a single clear pass line and exits 0 on success, matching the
project's test convention.

- **Differential_Test** — `make test-native-diff`. Compiles one float-exercising
  COBOL program twice: with the Patched_Compiler + `-fnative-float`, and with
  the Stock_Compiler. Runs both, compares their emitted numeric values in order,
  passes only when the counts match and every pair differs by ≤ `1e-12` (R9).
- **Codegen_Audit** — `make test-native-codegen`. For every program in its
  corpus: translate with the flag-off Patched_Compiler and with the
  Reference_Compiler (`cobc -C`), normalize the provenance comment lines, and
  require byte-for-byte identity (R10.1, R6); then translate with the flag on and
  confirm each covered statement went native and each excluded statement
  (`ROUNDED`, `ON SIZE ERROR`, refmod, non-eligible operand, `**`, `FUNCTION
  EXP`) stayed decimal (R10.2–R10.9).
- **Microbenchmark** — `make bench-native`. Times the Float_Hot_Path built by
  each compiler, ≥ 5 timed runs each after one discarded warm-up, same machine /
  workload / environment, Speedup = stock median / patched median, passes when
  Speedup ≥ 20 (R11).

A Python harness under `tools/` drives each test (classifying generated C,
comparing numbers, timing); the harnesses run through `make` with the venv env
the `Makefile` already exports, matching the "every command is a `make` command"
rule.

## Data Models

The design manipulates GnuCOBOL's existing parse tree and a few committed files;
it introduces no persistent data format of its own.

### Parse-tree nodes the patch reads and builds

| Node / field | Source | Used for |
| --- | --- | --- |
| `struct cb_field.usage` (`CB_USAGE_FLOAT`, `CB_USAGE_DOUBLE`, `CB_USAGE_COMP_5`) | `tree.h` | operand/target type test |
| `struct cb_field.id` → `b_<id>` | `tree.h`, `codegen.c` | field byte buffer in emitted C |
| `struct cb_reference.offset` | `tree.h` | reference-modification detection (R5.3) |
| `struct cb_binary_op.op` (`'+','-','*','/','^'`) | `tree.h` | operator; `'^'` exclusion (R5.5) |
| `CB_TAG_INTRINSIC` + the intrinsic's function id and argument list | `tree.h` | Covered_Intrinsic admission (EXP/SQRT/SIN/COS lowered to `exp`/`sqrt`/`sin`/`cos`, R4.9) vs non-covered `FUNCTION` exclusion (R5.6) |
| `struct cb_literal.{data,scale,sign}` | `tree.h` | emit C double constant |
| `current_statement->ex_handler`, `not_ex_handler` | `tree.h` | `ON SIZE ERROR` detection (R5.2) |
| `CB_PURPOSE(l)` round option in `cb_emit_arithmetic` | `typeck.c` | `ROUNDED` detection (R5.1) |
| typed funcalls `"$n"`, `"$k"`, `"$i"` | new | carry (target, op, expr) to codegen |

### Committed toolchain files (`toolchain/`, version-controlled)

| File | Content |
| --- | --- |
| `native-float.patch` | the single unified diff against pristine 3.2 (R3.1) |
| `native-float.README.md` | the Patch_Readme (R3.5–R3.8) |
| `gnucobol-3.2.sha256` | the pinned Source_Checksum `3bb48af46ced4779facf41fdc2ee60e4ccb86eaa99d010b36685315df39c2ee2` (R1.6, R2.5) |
| `build-toolchain.sh` | the Toolchain_Build_Script (R2.5) |

### Git-ignore changes

`.gitignore` already ignores `build/` (covering `build/toolchain` and
`build/toolchain-ref`, R2.4). One line is added, `toolchain/work/`, to ignore
the Work_Tree while leaving the four committed `toolchain/` files tracked (R2.4,
R2.5).

### Generated-C provenance lines (audit normalization)

The emitted C begins with comment lines from `codegen.c`. Three can differ
between two compilers for reasons unrelated to the translated code: "Generated
at" (pinned by exporting a fixed `SOURCE_DATE_EPOCH`), "GnuCOBOL build date"
(each compiler's own build time), and "Compile command" (the `cobc` path in
argv). The Codegen_Audit masks exactly these three comment lines before the
byte-for-byte comparison; everything else, every byte of translated code, must
match.

## Correctness Properties

*A property is a characteristic or behavior that should hold true across all
valid executions of a system — essentially, a formal statement about what the
system should do. Properties serve as the bridge between human-readable
specifications and machine-verifiable correctness guarantees.*

This feature suits property-based testing because the compiler transformation
is a pure function from COBOL source to generated C and from float inputs to
numeric results: the input space (operand values, statement kinds, surrounding
source) is large, and random variation is exactly what exposes a mis-classified
statement or a rounding mismatch. The toolchain acquisition (Requirement 1), the
file layout (Requirement 2), the patch/README artifacts (Requirement 3), the
`Makefile` selection (Requirement 8), the microbenchmark threshold (Requirement
11), and the suite gate (Requirement 12) are not input-varying pure functions;
they are verified by the example, smoke, and integration tests described in the
Testing Strategy, not by the properties below.

### Property 1: The native path agrees with the decimal path within tolerance

*For all* float-exercising programs built from a Covered_Statement and *for all*
`COMP-1`/`COMP-2` operand values drawn across the representable range, the value
the statement produces when compiled by the Patched_Compiler with
`-fnative-float` agrees with the value the same statement produces when compiled
by the Stock_Compiler within the Agreement_Tolerance — the absolute
Arithmetic_Tolerance `1e-12` for a pure-arithmetic value, and the combined
Intrinsic_Tolerance `max(1e-12, 1e-9 * max(|native|, |decimal|))` for a value
that flows through a Covered_Intrinsic — and the two builds produce the same
number of output values.

**Validates: Requirements 4.2, 4.5, 4.6, 4.7, 4.8, 4.9, 9.4, 9.5, 9.6**

### Property 2: Covered statements compile to the native path

*For all* programs whose statement is a Covered_Statement (a `COMPUTE`,
`ADD`, `SUBTRACT`, `MULTIPLY`, `DIVIDE`, or numeric comparison whose target and
every operand is a `COMP-1` item, a `COMP-2` item, a numeric literal, `ZERO`, or
a Covered_Intrinsic reference — `FUNCTION EXP`/`SQRT`/`SIN`/`COS` — whose
argument is built only from those operands, carrying no `ROUNDED`, no
`ON SIZE ERROR`, and no reference modification), the generated C emitted by the
Patched_Compiler with `-fnative-float` performs that statement's arithmetic or
comparison with inline C `double`/`float` operators (and a direct
`exp`/`sqrt`/`sin`/`cos` call for any Covered_Intrinsic) and contains no
`cob_decimal_*` or `cob_intr_*` call for it.

**Validates: Requirements 4.2, 4.3, 4.4, 4.9, 10.7, 10.10**

### Property 3: Excluded statements stay on the decimal path

*For all* programs whose statement carries any exclusion — a `ROUNDED` phrase, an
`ON SIZE ERROR` phrase, reference modification of its target or an operand, a
target or operand that is not an Eligible_Operand, an exponentiation (`**`)
operator, or an intrinsic `FUNCTION` reference — the generated C emitted by the
Patched_Compiler with `-fnative-float` still performs that statement through the
`cob_decimal_*` decimal runtime.

**Validates: Requirements 5.1, 5.2, 5.3, 5.4, 5.5, 5.6, 10.2, 10.3, 10.8, 10.9**

### Property 4: With the flag off, generated C is byte-for-byte the reference's

*For all* COBOL sources that both compilers accept, the generated C the
Patched_Compiler emits with the Native_Float_Flag absent is byte-for-byte
identical to the generated C the Reference_Compiler emits for the same source
with the same command-line options, once the non-code provenance comment lines
(generation timestamp, compiler build date, compile-command path) are masked.

**Validates: Requirements 6.1, 6.2, 6.3, 7.3, 10.1**

### Property 5: The optional integer-native path agrees exactly (stretch)

*For all* signed 4- or 8-byte `COMP-5` operand values, when the Integer_Native_Path
is implemented and `-fnative-float` is set, an eligible `ADD`, `SUBTRACT`, or
`MULTIPLY` over those operands produces exactly the value the Stock_Compiler's
decimal path produces (bit-for-bit, modular `int64` arithmetic), while a
`DIVIDE` or any statement with a non-`COMP-5` operand stays on the decimal path.

**Validates: Requirements 7.1, 7.2**

### Property 6: The acceptance ids are unchanged under the patched compiler

*For all* runs of the Runtime_Binary built by the Patched_Compiler on the fixed
Acceptance_Prompt "What is the capital of Poland?" decoded greedily to a
generation stop id, the emitted ids equal the Acceptance_Fixture `answer_ids`
`[791, 6864, 315, 28702, 374, 73276, 13]` in that order.

**Validates: Requirements 12.4, 12.5**

## Error Handling

Every failure path writes a diagnostic and terminates with the Failure_Exit_Code
(non-zero); every success terminates with the Success_Exit_Code (0). The patched
`cobc` itself adds no new error path — an ineligible statement is not an error,
it simply takes the decimal path.

| Stage | Condition | Behavior |
| --- | --- | --- |
| Toolchain download | source cannot be retrieved | diagnostic naming the download failure; exit non-zero before hashing/unpacking/building (R1.4) |
| Toolchain verify | computed SHA-256 ≠ pinned | diagnostic naming both the computed and the pinned value; exit non-zero before unpacking/building (R1.3) |
| Toolchain unpack | Work_Tree already populated | remove existing files first, then unpack, so the tree matches the tarball (R2.6) |
| Patch apply | any rejected or failed hunk | `patch` fails; script exits non-zero (R3.4) |
| Flag verify | patched `cobc` rejects `-fnative-float` | exit non-zero (R8.6, R8.7) |
| Differential_Test | either compilation fails | report the failed compilation; exit non-zero without comparing (R9.2) |
| Differential_Test | either build exits non-zero when run | report the failed build; exit non-zero without comparing (R9.3) |
| Differential_Test | value count mismatch, a pure-arithmetic pair outside `1e-12`, or a Covered_Intrinsic pair outside the combined abs/rel bound | report the differing value or the count mismatch; exit non-zero (R9.6) |
| Codegen_Audit | an excluded statement went native, or a covered one stayed decimal | report the offending statement; exit non-zero (R10.4) |
| Codegen_Audit | flag-off C differs from the reference (after masking) | report the differing program; exit non-zero (R10.1, R10.5) |
| Microbenchmark | Speedup < 20 | report the measured Speedup; exit non-zero (R11.5) |
| Test_Suite | any check fails under either compiler | report the failing check; exit non-zero (R12.5, R12.6) |

The patch preserves all stock error handling: `ON SIZE ERROR`, `ROUNDED`, and
overflow behavior are reached only on the decimal path, which the eligibility
test routes those statements onto unchanged. A statement the native path handles
has, by its eligibility conditions, no size-error or rounding phrase, so no
decimal-only diagnostic is lost.

## Testing Strategy

### Dual approach

- **Property tests** (the six properties above) verify the universal claims:
  native-vs-decimal numeric agreement, the native/decimal classification of
  covered and excluded statements, and the flag-off byte-identity. These are the
  heart of the correctness argument and run across many generated inputs.
- **Example, edge-case, smoke, and integration tests** verify the one-shot and
  wiring behavior that has no meaningful input to vary: the download/checksum
  gate and its diagnostics, the file layout and git-ignore, the patch/README
  artifacts, the `Makefile` compiler selection and rpath, the microbenchmark
  threshold, and the end-to-end suite and acceptance ids.

### Property-based testing library and configuration

- The properties are implemented in Python with **Hypothesis** (already pinned
  in `.venv`, `tech.md`), the project's established PBT library; nothing is
  hand-rolled.
- Each property test runs **at least 100 iterations** in its full profile and is
  tagged with a comment referencing its design property, in the format
  **Feature: m7-native-float-compiler, Property N: <property text>**.
- Two profiles follow the project rule (`workflow.md`): a **fast** profile
  (about 50 examples) runs per task; the **full** profile (≥ 100 examples) runs
  at checkpoints and the final gate. `COBOTRON_PBT` selects the profile and
  defaults to fast; every test is invoked through `make` (`make t T=…` or a
  `make test-*` target), never by calling Python directly.

### How native vs decimal is distinguished mechanically

The generated C is translated with `cobc -C` (no assemble, no link) into the
git-ignored `build/` area and scanned: a statement is on the **decimal path**
when its emitted C contains a `cob_decimal_*` call (or, for an intrinsic, a
`cob_intr_*` call), and on the **native path** when it does not (the native path
emits only inline `double`/`float` operators and, for a Covered_Intrinsic, a
direct `exp`/`sqrt`/`sin`/`cos` call). The scan keys off the per-statement
`/* Line: N : STMT : file */` comment `codegen.c` already emits, so each
statement's classification is attributed to its source line. This same
mechanical test backs Properties 2, 3, and the Codegen_Audit.

### Differential tolerance and comparison-operand scope (decisions 3 and 4)

The Differential_Test applies the Agreement_Tolerance per value by kind, not as a
single absolute bound. A value produced by a pure-arithmetic Covered_Statement
keeps the committed absolute Arithmetic_Tolerance `1e-12` — it is not loosened. A
value that flows through a Covered_Intrinsic uses the combined Intrinsic_Tolerance
`|native - decimal| <= max(1e-12, 1e-9 * max(|native|, |decimal|))`. The reason
is numeric, not a workaround: a libm `double` `exp` and the GMP-decimal `exp` of
the same double agree only to about 1 ULP of the result, and 1 ULP grows with
magnitude (`exp(30) ~ 1e13`, 1 ULP ~ `1e-3`), so a flat `1e-12` absolute bound
would be wrong for transcendentals, while `1e-9` relative is far tighter than any
model tolerance and still proves no change beyond rounding (R9.5, R9.6).

The comparison corpus is constrained at generation: each pair of numeric
comparison operands is either exactly equal or separated by more than the stock
decimal comparison's resolution (about `1e-7` relative; stock `cob_cmp` resolves
a `COMP-2` to about seven significant digits). This is deliberate. The native
IEEE-754 comparison is intentionally *finer* than stock's seven-digit decimal
comparison — a real full-profile differential run showed operands
`[-30.0, -29.999999999999996]` that native's true IEEE compare called `<` while
stock's decimal compare called equal. The test therefore does not assert
agreement at sub-stock-resolution adjacent-double operand pairs; this is a
generator-scope plus documentation choice (R9.8), not a loosening of a committed
tolerance to mask a defect, and the acceptance ids remain the final arbiter of
model correctness.

### Mapping properties and tests to `make` targets

| Property / check | Driver | `make` target |
| --- | --- | --- |
| P1 numeric agreement | Differential_Test harness | `make test-native-diff` |
| P2 covered → native, P3 excluded → decimal | Codegen_Audit classifier | `make test-native-codegen` |
| P4 flag-off byte identity | Codegen_Audit comparator | `make test-native-codegen` |
| P5 integer agreement (stretch) | Differential_Test harness | `make test-native-diff` |
| P6 acceptance ids | existing greedy acceptance check | `make test-m6` under the patched compiler |
| R11 Speedup ≥ 20 | Microbenchmark | `make bench-native` |
| R12 suite under both compilers | existing `make test` | `make test` and `make test COBC=cobc` |
| R1–R3, R8 artifacts/wiring | toolchain + make examples | `make toolchain`, `make test-native-codegen` |

### Cost control (project speed rules)

- Per task, run only that task's own target at the fast profile; the full
  property profiles, the `cobc -C` corpus sweep, the microbenchmark, and the
  full `make test` under both compilers run only at checkpoints and the final
  gate (`workflow.md`).
- Each property program is the smallest that proves the point (a handful of
  statements, a few values), so a per-task property run stays under a minute.
- The toolchain build (several minutes) and the earlier-milestone suites run
  only at the gate, or when a task changed their files; the `Makefile`'s real
  prerequisites keep an unchanged compiler, patch, or source from rebuilding.

### Unit and integration tests (non-property)

- **Differential_Test** control flow: one program that fails to compile and one
  value-count mismatch confirm the harness reports the failure and exits
  non-zero without comparing (R9.2, R9.3, R9.6).
- **Codegen_Audit corpus** (R10.6): at least one program per exclusion kind
  (`ROUNDED`, `ON SIZE ERROR`, reference modification, non-eligible operand,
  `**`, `FUNCTION EXP`) plus at least one Covered_Statement, so every
  classification branch is exercised at the checkpoint.
- **Toolchain** (R1, R2, R3): a constructed wrong pinned checksum confirms the
  mismatch diagnostic and non-zero exit; after a build, path locations and
  `git check-ignore` confirm the Work_Tree and output are ignored while the four
  committed files are tracked; static assertions confirm one patch file that
  applies with zero rejects, touches only pre-existing files, adds none, and a
  README naming the flag, the changed files, the IEEE-754-vs-decimal semantic
  difference, and GPL-3.0.
- **Makefile selection** (R8): example invocations confirm the patched compiler
  is used with the flag and rpath when present, the stock compiler with neither
  when absent, and the stock compiler under `COBC=cobc` even when the patched
  compiler exists.
- **Acceptance and invariance** (R12): the greedy run under the patched compiler
  emits the exact fixture ids, `make test COBC=cobc` stays green, and a check
  confirms no numeric tolerance was widened and no committed fixture changed.
