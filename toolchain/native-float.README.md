# native-float.patch

A patch to GnuCOBOL 3.2's `cobc` compiler that adds an opt-in `-fnative-float`
flag. With the flag set, `cobc` emits plain C `double`/`float` arithmetic for
pure binary-float statements, and lowers the four transcendental intrinsics
`FUNCTION EXP`/`SQRT`/`SIN`/`COS` to the C library `exp`/`sqrt`/`sin`/`cos`,
instead of lowering them to the GnuCOBOL decimal runtime. It is the M7b
deliverable of the COBOTRON project.

- **Applies to:** GnuCOBOL 3.2 release source
  (`gnucobol-3.2.tar.xz`, SHA-256
  `3bb48af46ced4779facf41fdc2ee60e4ccb86eaa99d010b36685315df39c2ee2`).
- **Apply with:** `patch -p1 < native-float.patch` from the unpacked
  `gnucobol-3.2/` directory. Every hunk applies cleanly with no rejected or
  failed hunk. (The COBOTRON `make toolchain` target does this automatically.)
- **License:** GPL-3.0, the same license as GnuCOBOL itself. This patch is a
  derivative work of GnuCOBOL and is distributed under GPL-3.0.

## What the patch adds

### The `-fnative-float` flag

The patch registers one new compiler flag, `-fnative-float`, which is **off by
default** (opt-in). `-fnative-float` enables the native path; `-fno-native-float`
disables it. With the flag absent, the compiler behaves exactly as the pristine
3.2 compiler does: every guard the patch adds is of the form
`if (cb_flag_native_float && eligible) { native } else { stock }`, so when the
flag is off the stock lowering runs verbatim and the generated C is byte-for-byte
identical to an unpatched build.

### What the flag changes: the Covered_Statement

When `-fnative-float` is set, the compiler emits the **native path** (inline C
`double`/`float` operators, no `cob_decimal_*` call) for a statement that is a
**Covered_Statement**, and the **decimal path** (the stock `cob_decimal_*` /
`cob_cmp` runtime calls) for everything else.

A statement is a Covered_Statement when **all** of the following hold:

1. It is a `COMPUTE`, `ADD`, `SUBTRACT`, `MULTIPLY`, `DIVIDE`, or a numeric
   comparison.
2. Its target and every operand is an **Eligible_Operand** — a `COMP-1`
   (C `float`) item, a `COMP-2` (C `double`) item, a numeric literal, or the
   figurative constant `ZERO` — or a **Covered_Intrinsic** reference whose
   single argument is composed only of Eligible_Operands and the `+`, `-`, `*`,
   `/` of those (see below).
3. It carries **no** `ROUNDED` phrase.
4. It carries **no** `ON SIZE ERROR` (or `NOT ON SIZE ERROR`) phrase.
5. It applies **no** reference modification to its target or any operand.
6. It contains **no** exponentiation operator (`**`).
7. It contains **no** intrinsic `FUNCTION` reference *other than* a
   Covered_Intrinsic. A non-covered intrinsic such as `FUNCTION LOG`,
   `FUNCTION EXP10`, or `FUNCTION ANNUITY` keeps the statement on the decimal
   path, whereas `FUNCTION EXP`/`SQRT`/`SIN`/`COS` are covered and go native.

Any statement that fails one of these conditions stays on the decimal path, even
with the flag on, so rounding, size-error, and non-covered intrinsic semantics
are unchanged.

A float `MOVE` is deliberately **not** covered: stock `cobc` already compiles a
same-usage float `MOVE` (COMP-2→COMP-2, COMP-1→COMP-1) to a direct byte copy
with no decimal runtime call, so the patch touches only the arithmetic and
comparison sites.

### The Covered_Intrinsics: EXP, SQRT, SIN, COS

The patch lowers exactly four transcendental intrinsic functions to their C
library counterparts when the function's single argument is composed only of
Eligible_Operands (and the `+`, `-`, `*`, `/` of those):

| COBOL intrinsic | C library call |
| --- | --- |
| `FUNCTION EXP (x)`  | `exp(x)`  |
| `FUNCTION SQRT (x)` | `sqrt(x)` |
| `FUNCTION SIN (x)`  | `sin(x)`  |
| `FUNCTION COS (x)`  | `cos(x)`  |

The argument is evaluated by the same native emitter, so a compound argument
such as `FUNCTION EXP (A - B)` becomes `exp(((...a...) - (...b...)))` with no
`cob_intr_*` (decimal intrinsic) call. A Covered_Intrinsic reference is admitted
only while its enclosing statement still carries no `ROUNDED` phrase, no
`ON SIZE ERROR` phrase, and no reference modification. Every **other** intrinsic
function (for example `FUNCTION LOG`) is not a Covered_Intrinsic and keeps the
decimal path.

Because the native path names `exp`/`sqrt`/`sin`/`cos` directly in the generated
C, the patch adds a flag-guarded `#include <math.h>` to the generated C (emitted
only when `-fnative-float` is on, so the flag-off output stays byte-for-byte the
reference compiler's), and the native build links **libm** explicitly with `-lm`.
libm is not a new dependency (`libcob` already pulls it in transitively), but the
object now references `exp`/`sqrt`/`sin`/`cos` directly, so the linker's
`--as-needed` default requires `-lm` to appear on the link line; the COBOTRON
`Makefile` adds `-lm` only on the native path, so the stock path and every
non-native link are unchanged.

### Read/store widths on the native path

- A `COMP-1` operand is widened to C `double` when read.
- A `COMP-2` operand is read directly as C `double`.
- A `COMP-2` target stores the computed `double` directly.
- A `COMP-1` target narrows the computed `double` to C `float` exactly once, at
  the store, preserving the single float32 rounding point the runtime places.
- A numeric literal is emitted as a C `double` constant; `ZERO` as `0.0`.
- A Covered_Intrinsic argument and result are evaluated in C `double`, narrowed
  to `float` only if the store target is a `COMP-1`.
- A numeric comparison emits the sign of `left - right` (`-1`/`0`/`1`) using C
  `double` comparison operators, matching the integer-sign contract the stock
  `cob_cmp` returns, so the enclosing conditional is unchanged.

## Exact semantic difference: native path vs decimal path

The native path performs **IEEE-754 binary floating-point arithmetic** (C
`double`, narrowed to `float` only at a `COMP-1` store) in place of the decimal
path's **arbitrary-precision decimal arithmetic** (GnuCOBOL's `cob_decimal_*`
GMP-backed runtime), and it evaluates a Covered_Intrinsic by the corresponding C
library function (`exp`, `sqrt`, `sin`, `cos`) on an IEEE-754 `double` in place
of the decimal intrinsic runtime (`cob_intr_*`). These are the only behavioral
differences, and they apply only to a Covered_Statement when the flag is on:

- The decimal path computes each operation in arbitrary-precision base-10 and
  rounds to the target's declared picture; the native path computes in binary
  double precision and rounds per IEEE-754.
- A Covered_Intrinsic on the decimal path is computed by the GMP-backed
  `cob_intr_*` runtime; on the native path it is the libm `double` function of
  the same name applied to the IEEE-754 `double` argument.
- For the pure binary-float operands the patch covers (`COMP-1`/`COMP-2`, which
  are already IEEE-754 single/double in storage), the two paths agree to within
  floating-point rounding. The COBOTRON Differential_Test holds a value from a
  pure-arithmetic Covered_Statement to an absolute tolerance of `1e-12`, and a
  value that flows through a Covered_Intrinsic to the combined absolute/relative
  bound `|native - decimal| <= max(1e-12, 1e-9 * max(|native|, |decimal|))`
  (a libm `double` transcendental and the GMP-decimal one of the same double
  agree only to about 1 ULP of the result, whose absolute size scales with
  magnitude, so a relative bound is used for transcendental values while the
  pure-arithmetic bound stays a flat `1e-12`).
- Every statement that relies on decimal semantics (`ROUNDED`,
  `ON SIZE ERROR`), on exact base-10 handling, on reference modification, on
  exponentiation, or on a non-covered intrinsic function stays on the decimal
  path, so its behavior is identical to the stock compiler.

## Files modified

The patch modifies exactly these three compiler source files, all of which
already exist in the pristine GnuCOBOL 3.2 source. It adds **no** new file.

- `cobc/flag.def` — registers the `-fnative-float` flag (one `CB_FLAG` entry in
  the X-macro flag table).
- `cobc/typeck.c` — the eligibility predicate (`native_float_operand_ok`,
  which admits the four Covered_Intrinsics `EXP`/`SQRT`/`SIN`/`COS`, and
  `native_float_eligible`) and the two guarded branch points: the native store
  in `cb_emit_arithmetic` and the native comparison in `cb_build_cond_default`.
- `cobc/codegen.c` — the flag-guarded `#include <math.h>` in
  `output_standard_includes`, and the lowering of the new `$n` (native store)
  and `$k` (native comparison) typed funcalls to inline C `double`/`float`,
  including the direct `exp`/`sqrt`/`sin`/`cos` call for a Covered_Intrinsic,
  with no `cob_decimal_*` or `cob_intr_*` call.

No other compiler source file is modified.
