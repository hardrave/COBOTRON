# Toolchain: the native-float `cobc` (M7b)

`cobc` is GnuCOBOL's COBOL-to-C compiler driver: it translates a `.cob` source
to C, then compiles and links that C. M7a showed that the runtime's float hot
path is slow because stock `cobc` lowers every `COMPUTE` over `COMP-2` fields
into a chain of GnuCOBOL `cob_decimal_*` arbitrary-precision decimal calls
(~0.7 us per operation). M7b fixes this by patching `cobc` itself with an
opt-in flag, `-fnative-float`, that makes it emit plain C `double`/`float`
arithmetic for pure-float statements and leaves everything else on the stock
decimal path. The project adds no C of its own; the compiler edits are delivered
as a single committed patch applied to the GPL-3.0 GnuCOBOL source.

## Where things live

Tracked, under `toolchain/` (committed):

- `gnucobol-3.2.sha256` — the pinned SHA-256 of the pristine GnuCOBOL 3.2
  release tarball; a fresh download is verified against it.
- `build-toolchain.sh` — the build script (three modes, below).
- `native-float.patch` — the single unified diff of the compiler edits
  (created in task 8.1).
- `native-float.README.md` — what the patch does, which files it touches, its
  IEEE-754-vs-decimal semantics, and its GPL-3.0 license (created in task 8.1).

Git-ignored (never committed):

- `toolchain/work/` — the unpacked (and, in the dev flow, edited) GnuCOBOL 3.2
  source tree. It lives under the workspace, not under `build/` or `/tmp`, so
  the compiler source stays readable while staying out of version control.
- `build/toolchain/` — the installed patched (or dev) `cobc`, its `libcob`, and
  headers. `build/toolchain-ref/` — the installed reference `cobc`.

## The three build modes

Each is a `make` target that runs `toolchain/build-toolchain.sh MODE`:

| Target           | Mode      | Prefix                  | Patch | Download/verify/wipe |
| ---------------- | --------- | ----------------------- | ----- | -------------------- |
| `make toolchain` | `patched` | `build/toolchain`       | yes   | yes                  |
| `make toolchain-ref` | `ref` | `build/toolchain-ref`   | no    | yes                  |
| `make toolchain-dev` | `dev` | `build/toolchain`       | no*   | no                   |

- **`patched`** (reproducible): download the pristine tarball into
  `toolchain/work/`, compute its SHA-256 and compare with the pinned value, wipe
  any existing unpacked tree, unpack, apply `native-float.patch`, then
  `./configure --prefix=build/toolchain && make && make install`, and finally
  verify the built `cobc` accepts `-fnative-float` (a hard failure if not). This
  is the checkpoint/gate build and is proven once the patch exists (task 8.1).
  On a download failure the script writes a diagnostic and stops before hashing;
  on a checksum mismatch it names both the computed and the pinned SHA-256 and
  stops before unpacking.
- **`ref`** (reference baseline): the same pristine source and build
  configuration, but the patch is **not** applied, installed into
  `build/toolchain-ref`. Used only as the byte-for-byte baseline for the
  flag-off generated-C comparison.
- **`dev`** (in-place incremental): skip download/verify/wipe and the patch, and
  run only `make && make install` from the already-configured `toolchain/work/`
  tree. GnuCOBOL's own make is incremental, so editing one `cobc/*.c` relinks
  `cobc` in seconds rather than the several-minute full build. The dev flow is
  how the compiler-internal tasks (the flag, the eligibility predicate, the
  native codegen) are built and probed before the edits are captured as the
  committed patch.

  *The dev build does not apply a patch — it builds whatever the work tree
  currently holds. Its `-fnative-float` check is a **warning**, not a failure:
  until the patch adds the flag (task 2.1), a dev build of pristine source does
  not accept it, yet the dev gate must still complete and print its ready line.
  Once the flag exists, the dev-built `cobc` accepts it and the check passes.

### Skipping the GnuCOBOL documentation build

COBOTRON needs only the compiler and its runtime pieces from this tree, not the
GnuCOBOL manuals. Every native-float edit changes a *help source* (`flag.def`,
`help.c`, …), and GnuCOBOL's build then tries to regenerate its documentation
from that: `cobc/Makefile` rebuilds the `cobc.1` man page with `help2man`, and
`doc/Makefile` rebuilds `cbhelp.tex` / `gnucobol.info` with `cobcinfo.sh`,
`makeinfo`, and `texi2dvi`. None of those are COBOTRON toolchain dependencies,
so on this host the regeneration fails and would block `make install`. The build
script therefore passes two overrides to GnuCOBOL's own `make` (both `patched`
and `dev`): `HELP2MAN=true` turns the man-page recipe into a no-op, and
`SUBDIRS=. lib libcob bin cobc config copy po extras` drops the `doc` (and
`tests`) subdirectories from the recursive build/install while still producing a
complete working `cobc` + `libcob` + runtime config/copybooks. The pinned 3.2
source's full `SUBDIRS` is `. lib libcob bin cobc config copy po extras doc
tests`.

## Why produced binaries need the `libcob` rpath

A patched GnuCOBOL 3.2 `cobc` links against its own `libcob.so.4`, which differs
from the system GnuCOBOL 3.1.2 `libcob` that Ubuntu 24.04 ships. A binary built
by the patched `cobc` must therefore find the 3.2 `libcob` at run time, not the
system one. The Makefile integration (task 6.1) sets a runtime library search
path (rpath) to `build/toolchain/lib` in every binary the patched `cobc`
produces, passing it through `cobc`'s `-Q` option (`cobc` rejects a bare
`-Wl,...`; `-Q <arg>` forwards `<arg>` straight to the linker). Builds forced
back to the stock compiler with `COBC=cobc` get neither the flag nor the rpath.
