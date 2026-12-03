# COBOTRON build entry point. `make help` lists the targets.

PY        := .venv/bin/python

# M7b compiler selection. The Patched_Compiler is the GnuCOBOL 3.2 cobc that
# `make toolchain` builds into build/toolchain with the -fnative-float patch;
# the stock compiler is the system cobc (GnuCOBOL 3.1.2). Default to the patched
# compiler when it is present, else the stock one (a plain `make` on a machine
# without the toolchain still builds, R8.2); `make COBC=cobc ...` forces the
# stock compiler with no native flag and no rpath even when the patched one is
# present (R8.5). NATIVE_FLAGS is -fnative-float, the linker rpath to the
# patched libcob, and -lm: a patched 3.2 cobc links libcob.so.4, which differs
# from the system 3.1.2 libcob, so a binary it produces must find that libcob at
# run time. cobc rejects a bare -Wl,...; -Q <arg> passes <arg> straight to the
# linker, which is how the rpath reaches the produced binary. -lm is required by
# -fnative-float specifically (M7b task 2.6): the native lowering of FUNCTION
# EXP/SQRT/SIN/COS names the C library exp/sqrt/sin/cos directly in the generated
# C, so the object has a DIRECT reference to libm, which libcob's transitive libm
# dependency does not satisfy under the linker's --as-needed default ("DSO
# missing from command line"). It is passed via -Q so cobc places it after the
# object on the link line (--as-needed then keeps it); it is in the native-only
# NATIVE_FLAGS, so the stock path is unchanged and non-native links drop it.
TOOLCHAIN_COBC := build/toolchain/bin/cobc
TOOLCHAIN_LIB  := build/toolchain/lib
ifeq ($(origin COBC),undefined)
  ifneq ($(wildcard $(TOOLCHAIN_COBC)),)
    COBC         := $(TOOLCHAIN_COBC)
    NATIVE_FLAGS := -fnative-float -Q "-Wl,-rpath,$(abspath $(TOOLCHAIN_LIB))" -Q -lm
  else
    COBC         := cobc
    NATIVE_FLAGS :=
  endif
else
  NATIVE_FLAGS :=
endif
# -I cobol/copy so COPY "<name>.cpy" finds the shared copybooks (the M3
# loader and its test drivers are the first COBOL sources to use COPY).
# NATIVE_FLAGS (empty on the stock compiler) folds in -fnative-float, the
# libcob rpath, and -lm when the patched compiler is selected; OBJ_COBFLAGS is
# derived from COBFLAGS (it only strips -x), so the per-operator object compiles
# and the final link both carry the flag, the rpath, and the libm link the
# native FUNCTION EXP/SQRT/SIN/COS lowering needs.
COBFLAGS  := -x -free -fstatic-call -I cobol/copy $(NATIVE_FLAGS)
BLAS_LIB  := -lopenblas
# Where `make bench-genc` writes the `cobc -C` output and the selected COMP-2
# excerpt. Git-ignored under build/; no .c source is ever committed.
GENC_DIR  := build/genc
CONFIG    ?=
LINT_DIRS := tools tests/python
# `test` passes make to its script through SUBMAKE, not $(MAKE): GNU make runs
# any recipe line that names $(MAKE) even under `make -n`.
SUBMAKE   := $(MAKE)

export PYTHONPATH := $(CURDIR)
export PYTHONPYCACHEPREFIX := $(CURDIR)/build/pycache

.DEFAULT_GOAL := help

.PHONY: help bootstrap venv venv-check toolchain toolchain-ref toolchain-dev toolchain-check test-toolchain test-native-flag test-native-arith test-native-compare test-native-exclude test-native-intrinsic test-native-identity test-native-make test-native-diff test-native-codegen download check-config convert inspect-weights \
        inspect-tokenizer fixtures lint test test-fixtures-determinism bench bench-genc bench-native bench-m10 bench-m10-long check-docs \
        test-m1 test-m2 test-blas test-platform test-ffi-audit \
        test-m3 test-weight-loader test-query-projection \
        test-m4 test-tokenizer \
        test-m5 test-rmsnorm test-rope test-attention test-ffn test-header-scalars \
        test-sampler test-chat-sys test-m6 \
        test-output-router test-streamer test-tui test-m8-args \
        test-m8-plain test-m8-stream test-m8-byte-parity test-m8-no-color \
        test-m8-launch-checks test-m8-wrap test-m8-tui test-m8-launch-kill \
        test-m8-tui-checks test-m8 test-m8b-screenmodel \
        test-m8b-pinned-header test-m8b-live-panel test-m8b-scroll-region \
        test-m8b-teardown test-m8b-launcher-kill test-m8b-no-colour \
        test-m8b-router-scan test-m8b test-m8c-cursor-colour test-m8c-ctrl-c \
        test-m8c test-m8d-prompt-intensity test-m8d test-install-smoke test-install

# The M2 property drivers that test-m2 runs alongside the M2_Test_Suite.
M2_PROPERTY_DRIVERS := test_blas_gemv test_blas_gemm test_blas_threads \
                       test_wrapper_contract test_platform_map test_platform_clock \
                       test_ffi_audit_classify

# The M3 property and drift drivers that test-m3 runs at COBOTRON_PBT=full
# alongside the two COBOL gate drivers, the Oracle verification, and the
# broken-file refusal driver.
M3_PROPERTY_DRIVERS := test_weight_loader_canonical test_weight_loader_arch \
                       test_compare_dump test_break_weights \
                       test_weight_loader_checksum test_weight_loader_read \
                       test_weight_loader_name \
                       test_oracle

# Shared prerequisites of the M3 COBOL binaries: the loader, the two wrappers it
# calls, and the three copybooks they COPY. Listing the copybooks as
# prerequisites means a copybook change recompiles only the binaries that use it.
WL_SOURCES := cobol/weight-loader.cob cobol/platform.cob cobol/blas.cob
WL_COPYBOOKS := cobol/copy/weight-loader.cpy cobol/copy/architecture.cpy \
                cobol/copy/canonical-order.cpy

# The M4 tokenizer run unit: the four tokenizer programs plus the platform
# wrapper they map the file through. No blas.cob and no -lopenblas: M4 touches
# no floating-point math (R15.1), and reuses the project COBFLAGS unchanged
# (-x -free -fstatic-call -I cobol/copy), with no C source among the inputs.
TOK_SOURCES := cobol/tokenizer-init.cob cobol/tokenizer-encode.cob \
               cobol/tokenizer-decode.cob cobol/tokenizer-chat.cob \
               cobol/platform.cob
TOK_COPY := cobol/copy/tokenizer.cpy

# The fast-profile per-task property drivers test-tokenizer runs (R15.6, R15.7):
# every M4 property driver except the SHA-256 acceptance check. Run at
# COBOTRON_PBT=fast; the sweep runs its fast profile here, its full ~300-string
# profile only in test-m4.
TOK_PROPERTY_DRIVERS := test_break_tokenizer test_tokenizer_refuse \
                        test_tokenizer_utf8 test_tokenizer_classes \
                        test_tokenizer_merge_lookup test_tokenizer_pretok \
                        test_tokenizer_parity test_tokenizer_nospecial \
                        test_tokenizer_altprobe test_tokenizer_sweep \
                        test_tokenizer_roundtrip test_tokenizer_budget

# The full-profile property and parity drivers test-m4 runs at COBOTRON_PBT=full
# (R15.5): the Parity_Test, Sweep_Test, Alternative_Probe_Test and the remaining
# property drivers. The Python acceptance test (SHA-256 + the 42 prompt ids) is
# run separately in the test-m4 recipe, not here, and the per-task-only pretok
# and budget examples are not re-run at the checkpoint.
M4_PROPERTY_DRIVERS := test_break_tokenizer test_tokenizer_refuse \
                       test_tokenizer_utf8 test_tokenizer_classes \
                       test_tokenizer_merge_lookup test_tokenizer_parity \
                       test_tokenizer_nospecial test_tokenizer_altprobe \
                       test_tokenizer_sweep test_tokenizer_roundtrip

# The M5 forward pass. The seven runtime operator programs are compiled to
# object modules (FW_OBJECTS), so a change to one operator recompiles only its
# object and relinks only the binaries that include it (R13.6, R13.7).
# cobol/cobotron.cob is the run-unit main that links all seven into
# build/cobotron. Reuses the project COBFLAGS (-x -free -fstatic-call
# -I cobol/copy) and -lopenblas, with no C source among the inputs (R13.1).
FW_SOURCES := cobol/rmsnorm.cob cobol/rope-init.cob cobol/rope.cob \
              cobol/kv-cache.cob cobol/attention.cob cobol/ffn.cob \
              cobol/forward.cob
# The shared copybooks the operator objects and the forward-pass drivers COPY.
# Listing them as prerequisites of every operator object means a copybook change
# recompiles the operator objects that depend on them (here, all of them).
FW_COPY := cobol/copy/forward.cpy cobol/copy/rope.cpy \
           cobol/copy/forward-stages.cpy cobol/copy/weight-loader.cpy
# One object module per runtime operator: cobol/rmsnorm.cob -> build/obj/rmsnorm.o.
FW_OBJECTS := $(patsubst cobol/%.cob,build/obj/%.o,$(FW_SOURCES))
# Object-module compile flags: the project COBFLAGS with -x removed. A module
# object (cobc -c) must NOT carry -x, or cobc emits a main() into every object
# and the link fails with "multiple definition of main"; the single main() is
# generated by the -x link step that compiles the main .cob source (cobotron, or
# a test driver) alongside the operator objects.
OBJ_COBFLAGS := $(filter-out -x,$(COBFLAGS))

# M8 UI object modules. The three new runtime programs (Output_Router,
# Streamer, TUI) are compiled to object modules with OBJ_COBFLAGS, exactly like
# the M5 operators, and linked into build/cobotron (the link line is extended in
# M8 task 4.3). Task 1.1 added the Output_Router object; task 2.1 appends the
# Streamer object (streamer.o); tui.o is appended by task 3.1. The shared UI
# copybooks are listed as prerequisites of each object below, so a copybook edit
# recompiles only the dependent objects.
M8_OBJECTS := build/obj/output-router.o build/obj/streamer.o build/obj/tui.o

# The full-profile property drivers test-m5 runs at COBOTRON_PBT=full: the PBT of
# tasks 2.2, 3.3, 4.2, 5.2, 6.2 and 7.2 (one per operator plus forward
# determinism). The per-task gates run these same drivers at COBOTRON_PBT=fast.
M5_PROPERTY_DRIVERS := test_rmsnorm_prop test_rope_prop test_kv_cache_prop \
                       test_attention_prop test_ffn_prop \
                       test_forward_determinism

help: ## List the make targets with a one-line description each
	@awk 'BEGIN { FS = ":.*## " } \
	     /^[A-Za-z0-9_.-]+:.*## / { printf "%-26s %s\n", $$1, substr($$2, 1, 80) }' \
	     $(MAKEFILE_LIST)

bootstrap: ## Check the Ubuntu packages and offer to install missing ones with sudo
	@bash scripts/bootstrap.sh

venv: ## Create or repair .venv with the exact pins of requirements.lock (CPU torch)
	@bash scripts/venv.sh

venv-check: ## Check .venv: Python 3.12, every pin installed, no extras, no CUDA torch
	@if [ ! -x $(PY) ]; then \
	    echo "MISMATCH .venv missing (run make venv)"; \
	    echo "VENV CHECK: FAILED"; \
	    exit 1; \
	fi
	@$(PY) -m tools.venv_check

# M7b toolchain targets. `cobc` is GnuCOBOL's COBOL-to-C compiler; these build
# a GnuCOBOL 3.2 cobc that M7b patches to emit native float math. See
# docs/toolchain.md. toolchain/work/ (unpacked source) and build/ (the built
# cobc) are git-ignored; the checksum, script and patch under toolchain/ are
# tracked. Toolchain builds are slow one-time costs, run by hand, not in `test`.
toolchain: ## Reproducible patched cobc: verify source, apply patch, build into build/toolchain
	@bash toolchain/build-toolchain.sh patched

toolchain-ref: ## Reference cobc: pristine source, no patch, built into build/toolchain-ref
	@bash toolchain/build-toolchain.sh ref

toolchain-dev: ## Incremental dev rebuild of the patched cobc from the configured work tree
	@bash toolchain/build-toolchain.sh dev

# test-toolchain (M7b task 1.2): exercise build-toolchain.sh's download/verify/
# unpack failure paths (checksum mismatch R1.3, download failure R1.4, re-unpack
# wipe R2.6) through its COBOTRON_TC_* testing overrides. The script's selftest
# hook runs only those helpers, so this never re-downloads the real tarball and
# never builds the compiler; the gate stays well under a minute.
test-toolchain: ## Smoke-test the toolchain script's checksum/download/unpack failure paths (fast)
	@bash tests/integration/toolchain-verify.sh

# test-native-flag (M7b task 2.1): prove the patched cobc in build/toolchain
# registers the opt-in -fnative-float flag (accepts -fnative-float and
# -fno-native-float on a -fsyntax-only compile, lists it in --help). Fast: a
# few -fsyntax-only probes against the already-built compiler, no model, no
# rebuild. Requires `make toolchain-dev` to have built the patched compiler.
test-native-flag: ## Assert the patched cobc accepts -fnative-float / -fno-native-float and lists it in --help
	@bash tests/integration/native-flag.sh

# test-native-arith (M7b tasks 2.2 and 2.3): prove -fnative-float routes covered
# arithmetic onto the native path (inline C double/float, no cob_decimal_* call,
# keyed off the per-statement Line comment) and that the native build's printed
# values agree with the stock system cobc build within 1e-12 (Property 1
# partial). Probe A covers COMPUTE/ADD/SUBTRACT/MULTIPLY/DIVIDE on COMP-2 (2.2);
# probe B covers COMP-1 targets/operands, mixed COMP-1/COMP-2 statements, and
# literal/ZERO operands, asserting a single (float) narrow at each COMP-1 store
# and zero at each COMP-2 store (2.3). Fast: two small probes, a few compiles,
# no model. Requires `make toolchain-dev` to have built cobc.
test-native-arith: ## Assert covered float arithmetic goes native and agrees with stock within 1e-12
	@bash tests/integration/native-arith.sh

# test-native-compare (M7b task 2.4): prove -fnative-float routes a covered
# numeric comparison onto the native path (the "$$k" funcall, lowered to the
# inline C sign of left-right `((L<R)?-1:(L>R)?1:0)`, no cob_cmp/cob_decimal_*
# call, keyed off the per-statement Line comment) and that the branch taken for
# every relation (<, >, =, <=, >=, <>) across constructed value pairs -- ties,
# sign changes, zero -- matches the stock system cobc build (Property 2 partial,
# R4.8). Fast: one small probe, a few compiles, no model. Requires `make
# toolchain-dev` to have built cobc.
test-native-compare: ## Assert covered float comparisons go native and take the same branch as stock
	@bash tests/integration/native-cmp.sh

# test-native-exclude (M7b task 2.5): prove -fnative-float leaves every excluded
# statement on the stock Decimal_Path. One probe per exclusion kind -- ROUNDED
# (R5.1), ON SIZE ERROR (R5.2), reference modification of an operand (R5.3), a
# non-Eligible_Operand COMP-3 or DISPLAY item (R5.4), ** exponentiation (R5.5),
# and a non-covered intrinsic FUNCTION LOG (R5.6) -- is translated with cobc -C
# -fnative-float and its statement of interest, keyed off the per-statement Line
# comment, must show the decimal marker (cob_decimal_* for arithmetic, cob_cmp
# for the comparison) and no native marker (Property 3). EXP/SQRT/SIN/COS are
# Covered_Intrinsics (task 2.6) and are deliberately absent here. A covered
# COMP-2 COMPUTE control must go native, so "stays decimal" is not vacuous.
# Fast: a handful of tiny -C translations, no model, no rebuild. Requires `make
# toolchain-dev` to have built cobc.
test-native-exclude: ## Assert excluded float statements (ROUNDED, SIZE ERROR, refmod, **, non-covered FUNCTION, non-float) stay decimal
	@bash tests/integration/native-exclude.sh

# test-native-intrinsic (M7b task 2.6): prove -fnative-float lowers the four
# Covered_Intrinsics FUNCTION EXP/SQRT/SIN/COS to the C library exp/sqrt/sin/cos
# (R4.9, R4.10, R10.10, Property 1). One probe exercises all four on COMP-2 and
# COMP-1 arguments plus a compound FUNCTION EXP (A - B). Checks: (1) flag-on
# codegen -- every covered COMPUTE shows a bare exp/sqrt/sin/cos call and inline
# store with no cob_intr_*/cob_decimal_*, keyed off the per-statement Line
# comment; (2) a flag-off control proving the native lowering is the flag's
# doing (the same intrinsics go decimal, cob_intr_*); (3) libm linkage -- the
# native main object references libm directly, so the link needs -lm (the one
# new link flag; libcob's transitive libm does not satisfy a direct reference);
# (4) a differential run agreeing with the stock build within the combined
# Intrinsic_Tolerance max(1e-12, 1e-9*max(|n|,|d|)). Fast: one probe, a few
# compiles, no model. Requires `make toolchain-dev` to have built cobc.
test-native-intrinsic: ## Assert FUNCTION EXP/SQRT/SIN/COS go native via libm and agree with stock within the combined tolerance
	@bash tests/integration/native-intrinsic.sh

# test-native-identity (M7b task 3.1): prove the flag-off byte invariance
# (Property 4, R6.1/6.2/6.3/10.1). For a small corpus (a covered-statement
# program, an excluded-statement program, and the runtime hot files
# cobol/rmsnorm.cob, cobol/rope.cob, cobol/ffn.cob) it translates each source to
# C with the flag-OFF patched cobc (build/toolchain) and the pristine reference
# cobc (build/toolchain-ref), masks only the three provenance comment lines
# ("Generated at" pinned via a fixed SOURCE_DATE_EPOCH, "GnuCOBOL build date",
# "Compile command"), and requires byte-for-byte identity with zero differing
# bytes. Requires BOTH `make toolchain-dev` (patched) and `make toolchain-ref`
# (reference) to have built their compilers; the reference build is the slow
# one-time checkpoint cost. Fast once built: a handful of `cobc -C` translations,
# no model, no rebuild.
test-native-identity: ## Assert flag-off generated C is byte-for-byte the reference compiler's (3 provenance lines masked)
	@bash tests/integration/native-identity.sh

# test-native-make (M7b task 6.1): prove the Makefile's compiler selection
# (R8.1-R8.5). The script drives this same Makefile three ways through nested
# `make` invocations -- default (patched present, no override), COBC=cobc
# (forced stock), and a simulated "no patched compiler" via a bogus
# TOOLCHAIN_COBC path -- and checks the selected COBC and COBFLAGS plus a freshly
# built tiny binary: with the patched compiler it must bind
# build/toolchain/lib/libcob.so.4 (ldd) and be compiled with -fnative-float;
# with COBC=cobc neither the flag nor the rpath is applied. Fast: a few trivial
# compiles, no model, no rebuild of the runtime. Requires `make toolchain-dev`
# to have built the patched compiler for the default case.
test-native-make: ## Assert the Makefile picks the patched cobc + -fnative-float + libcob rpath, and COBC=cobc forces stock
	@bash tests/integration/native-make.sh

# test-native-diff (M7b task 7.1): the Differential_Test (Property 1 full). It
# compiles ONE float-exercising COBOL corpus (tools/native_diff.py's
# DIFFERENTIAL_PROGRAM, whose covered COMPUTE/ADD/SUBTRACT/MULTIPLY/DIVIDE and
# comparisons the flag routes onto the Native_Path) with the patched cobc +
# -fnative-float and with the stock system cobc, then feeds the two built
# binaries many Hypothesis-generated COMP-1/COMP-2 operand sets and requires
# their printed values to match in count and agree within 1e-12 (R9.1, R9.4,
# R9.5). Four failure-path controls assert the harness reports and exits
# non-zero on a compile failure (R9.2), a non-zero run (R9.3), a value-count
# mismatch and an over-tolerance pair (R9.6, naming the offending value). The
# corpus is compiled once and run per example, so the fast profile stays well
# under a minute. COBOTRON_PBT defaults to fast per task; the checkpoint runs
# COBOTRON_PBT=full. Requires `make toolchain-dev` to have built the patched
# compiler; the stock cobc comes from PATH (override with STOCK_COBC).
test-native-diff: ## Differential_Test: native vs stock float arithmetic agree within 1e-12 over random inputs
	@COBOTRON_PBT=$${COBOTRON_PBT:-fast} $(PY) tests/python/test_native_diff.py

# test-native-codegen (M7b task 7.2, extended by 7.3 and 7.4): the Codegen_Audit.
# The full audit runs three flag checks together over the corpus.
# Task 7.2's gate is the flag-OFF byte-identity sweep (Property 4, R6.1/6.2/6.3,
# R10.1, R10.5). For every program in the audit corpus (tools/native_codegen_
# audit.py's CORPUS: a Covered_Statement plus one program per exclusion kind --
# ROUNDED, ON SIZE ERROR, operand reference modification, a non-Eligible_Operand,
# ** exponentiation, FUNCTION EXP, R10.6) it translates the source to C with the
# flag-OFF patched cobc (build/toolchain) and the pristine reference cobc
# (build/toolchain-ref), masks only the three provenance comment lines
# ("Generated at" pinned via a fixed SOURCE_DATE_EPOCH, "GnuCOBOL build date",
# "Compile command"), and requires byte-for-byte identity, reporting the
# differing program on failure. Task 7.3 adds the flag-ON covered-statement check
# (Property 2, R10.7/R10.4): the Covered_Statement program, translated with
# -fnative-float, must put every classified statement on the Native_Path (inline
# double/float, no cob_decimal_*), and a covered statement that went decimal fails
# naming the offending statement. Task 7.4 adds the flag-ON excluded-statement
# check (Property 3, R10.2/10.3/10.8/10.9/R10.4): each excluded program (ROUNDED,
# ON SIZE ERROR, operand reference modification, a non-Eligible_Operand, **,
# FUNCTION EXP), translated with -fnative-float, must keep every classified
# statement on the Decimal_Path (a cob_decimal_* / cob_cmp call), and an excluded
# statement that went native fails naming the offending statement. The classifier
# keys off the per-statement Line comment. COBOTRON_PBT defaults to fast per task;
# the checkpoint runs COBOTRON_PBT=full. Requires BOTH `make toolchain-dev`
# (patched) and `make toolchain-ref` (reference) to have built their compilers.
test-native-codegen: ## Codegen_Audit: flag-off C matches reference + covered go native + excluded stay decimal over the audit corpus
	@COBOTRON_PBT=$${COBOTRON_PBT:-fast} $(PY) tests/python/test_native_codegen.py

toolchain-check: build/test-toolchain ## Build the COBOL+OpenBLAS smoke test, run it with 1 and 4 threads
	@for n in 1 4; do \
	    echo "toolchain-check: OPENBLAS_NUM_THREADS=$$n"; \
	    OPENBLAS_NUM_THREADS=$$n build/test-toolchain || exit $$?; \
	    echo "toolchain-check: OPENBLAS_NUM_THREADS=$$n, stdout is a pipe"; \
	    { OPENBLAS_NUM_THREADS=$$n build/test-toolchain; \
	      echo $$? > build/test-toolchain.status; } | cat; \
	    st=$$(cat build/test-toolchain.status); \
	    rm -f build/test-toolchain.status; \
	    [ "$$st" -eq 0 ] || exit $$st; \
	done

download: ## Fetch missing checkpoint files at the locked revision, verified by SHA-256
	@$(PY) -m tools.download

check-config: ## Check config.json (or CONFIG=path), tokenizer, generation config vs constants
	@$(PY) -m tools.check_config $(if $(CONFIG),--config "$(CONFIG)")

convert: ## Regenerate models/cobotron/weights.bin and tokenizer.bin, print their SHA-256
	@bash scripts/convert.sh

inspect-weights: ## Print the header fields and 146 tensor entries of models/cobotron/weights.bin
	@$(PY) -m tools.inspect_weights

inspect-tokenizer: ## Print the header, section summaries and class tables of the tokenizer.bin
	@$(PY) -m tools.inspect_tokenizer

fixtures: ## Write tests/fixtures/acceptance.json, then tokenizer-cases.json (no clobber)
	@$(PY) -m tools.make_fixtures

lint: ## Run ruff check and ruff format --check (no fixes) over tools/ and tests/python/
	@want=$$(sed -n 's/^ruff==//p' requirements.lock); \
	if [ ! -x .venv/bin/ruff ]; then \
	    echo "LINT: expected ruff $$want"; \
	    echo "LINT: venv missing"; \
	    exit 1; \
	fi; \
	have=$$(.venv/bin/ruff --version | awk '{ print $$2 }'); \
	if [ -z "$$want" ] || [ "$$have" != "$$want" ]; then \
	    echo "LINT: expected ruff $$want"; \
	    echo "LINT: installed ruff $$have"; \
	    exit 1; \
	fi; \
	check=0; fmt=0; \
	.venv/bin/ruff check --no-fix --config ruff.toml $(LINT_DIRS) || check=1; \
	.venv/bin/ruff format --check --config ruff.toml $(LINT_DIRS) || fmt=1; \
	[ $$check -eq 0 ] || echo "LINT: check failed"; \
	[ $$fmt -eq 0 ] || echo "LINT: format-check failed"; \
	if [ $$check -ne 0 ] || [ $$fmt -ne 0 ]; then exit 1; fi; \
	echo "LINT: ok"

test-m1: ## Run the M1 test suite in order; final line M1 TESTS: all passed
	@MAKE="$(SUBMAKE)" bash scripts/run-tests.sh

test-m2: ## Run M2 suite + property drivers; final line M2 TESTS: all passed
	@failed=""; \
	for t in test-blas test-platform test-ffi-audit; do \
	    "$(SUBMAKE)" -s --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	for d in $(M2_PROPERTY_DRIVERS); do \
	    COBOTRON_PBT=full $(PY) tests/python/$$d.py || failed="$$failed $$d"; \
	done; \
	if [ -n "$$failed" ]; then \
	    echo "M2 TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M2 TESTS: all passed"

test-blas: build/test-blas ## Run build/test-blas with 1 then 4 OpenBLAS threads
	@st=0; \
	for n in 1 4; do \
	    echo "test-blas: OPENBLAS_NUM_THREADS=$$n"; \
	    OPENBLAS_NUM_THREADS=$$n build/test-blas || st=$$?; \
	done; \
	exit $$st

test-platform: build/test-platform ## Run build/test-platform piped, then under a pseudo-terminal
	@st=0; \
	echo "test-platform: stdout is a pipe"; \
	{ build/test-platform; echo $$? > build/test-platform.status; } | cat; \
	rst=$$(cat build/test-platform.status); rm -f build/test-platform.status; \
	[ "$$rst" -eq 0 ] || st=$$rst; \
	echo "test-platform: under a pseudo-terminal"; \
	script -qec build/test-platform /dev/null || st=$$?; \
	exit $$st

test-ffi-audit: ## Run the FFI audit: no C source, no stray library calls
	@$(PY) tests/python/test_ffi_audit.py

test-m3: ## Run M3 COBOL gates, Oracle verify, refusals, full properties
	@failed=""; \
	for t in test-weight-loader test-query-projection; do \
	    "$(SUBMAKE)" -s --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	$(PY) -m tools.oracle --verify || failed="$$failed oracle-verify"; \
	for d in $(M3_PROPERTY_DRIVERS); do \
	    COBOTRON_PBT=full $(PY) tests/python/$$d.py || failed="$$failed $$d"; \
	done; \
	if [ -n "$$failed" ]; then \
	    echo "M3 TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M3 TESTS: all passed"

test-weight-loader: build/test-weight-loader ## Run the Weight_Loader spot-check and broken-file refusals
	@build/test-weight-loader

test-query-projection: build/test-query-projection ## Run the layer.0.wq query projection vs the Oracle
	@build/test-query-projection

test-tokenizer: ## Per-task gate: fast property drivers, then Tokenizer_Test
	@for b in build/test-tokenizer build/tok-cli build/tokenizer-harness; do \
	    "$(SUBMAKE)" -s --no-print-directory $$b || exit 1; \
	done
	@failed=""; \
	for d in $(TOK_PROPERTY_DRIVERS); do \
	    COBOTRON_PBT=fast $(PY) tests/python/$$d.py || failed="$$failed $$d"; \
	done; \
	if [ -n "$$failed" ]; then \
	    echo "TOKENIZER TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	build/test-tokenizer

test-m4: ## Run M4 Tokenizer_Test, full parity/sweep/properties, acceptance
	@for b in build/test-tokenizer build/tok-cli build/tokenizer-harness; do \
	    "$(SUBMAKE)" -s --no-print-directory $$b || { echo "M4 TESTS: FAILED: build $$b"; exit 1; }; \
	done
	@failed=""; \
	build/test-tokenizer || failed="$$failed test-tokenizer"; \
	for d in $(M4_PROPERTY_DRIVERS); do \
	    COBOTRON_PBT=full $(PY) tests/python/$$d.py || failed="$$failed $$d"; \
	done; \
	$(PY) tests/python/test_acceptance_prompt.py || failed="$$failed test_acceptance_prompt"; \
	if [ -n "$$failed" ]; then \
	    echo "M4 TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M4 TESTS: all passed"

test-rmsnorm: build/test-rmsnorm ## Per-task gate: RMSNorm vs the Oracle attn_norm row 0
	@build/test-rmsnorm

test-rope: build/test-rope ## Per-task gate: RoPE rotate-half vs the Oracle q_rope/k_rope
	@build/test-rope

test-attention: build/test-attention ## Per-task gate: GQA attention vs the Oracle context
	@build/test-attention

test-ffn: build/test-ffn ## Per-task gate: SwiGLU vs the Oracle swiglu row
	@build/test-ffn

test-header-scalars: build/test-header-scalars ## Per-task gate: WL-HEADER-SCALARS vs arch cpy
	@build/test-header-scalars

test-sampler: build/test-sampler ## Per-task gate: Sampler selection rules on constructed logits
	@build/test-sampler

test-output-router: build/test-output-router ## Per-task gate: Output_Router colour-off/on OR-SGR payloads and ESC[0m reset
	@build/test-output-router

test-streamer: build/test-streamer ## Per-task gate: Streamer UTF-8 holdover + Plain_Mode byte parity
	@build/test-streamer

test-tui: build/test-tui ## Per-task gate: TUI banner/rule/prompt/label text, Facts_Line, no escape byte
	@build/test-tui

test-chat-sys: build/test-chat-sys ## Per-task gate: TK-CHAT-SYS parity with TK-CHAT
	@build/test-chat-sys

test-m5: ## Build cobotron+drivers; run operators, full props, FFI audit, M5_Gate
	@for b in build/cobotron build/test-rmsnorm build/test-rope build/test-attention \
	          build/test-ffn build/forward-dump build/forward-harness; do \
	    "$(SUBMAKE)" -s --no-print-directory $$b || { echo "M5 TESTS: FAILED: build $$b"; exit 1; }; \
	done
	@failed=""; \
	for t in test-rmsnorm test-rope test-attention test-ffn; do \
	    "$(SUBMAKE)" -s --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	for d in $(M5_PROPERTY_DRIVERS); do \
	    COBOTRON_PBT=full $(PY) tests/python/$$d.py || failed="$$failed $$d"; \
	done; \
	"$(SUBMAKE)" -s --no-print-directory test-ffi-audit || failed="$$failed test-ffi-audit"; \
	$(PY) -m tools.m5_gate || failed="$$failed m5-gate"; \
	if [ -n "$$failed" ]; then \
	    echo "M5 TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M5 TESTS: all passed"

test: ## Run test-m1 … test-m5 in order; final line M5 TESTS: all passed
	@st=0; \
	"$(SUBMAKE)" --no-print-directory test-m1 || st=1; \
	"$(SUBMAKE)" --no-print-directory test-m2 || st=1; \
	"$(SUBMAKE)" --no-print-directory test-m3 || st=1; \
	"$(SUBMAKE)" --no-print-directory test-m4 || st=1; \
	"$(SUBMAKE)" --no-print-directory test-m5 || st=1; \
	exit $$st

test-fixtures-determinism: ## Run make fixtures twice in place; acceptance.json hashes must be equal
	@bash tests/integration/fixtures-determinism.sh

# bench (M7a task 3.2): the full benchmark. Depends on build/cobotron so a
# changed runtime source relinks the committed binary first (recompiling only
# the COBOL that changed) and on bench-genc so build/genc/rmsnorm.c and
# build/genc/excerpt.txt exist before the report embeds the excerpt. The recipe
# runs the Python harness (tools.bench), which performs all ten Benchmark_Runs,
# the Acceptance_Check, and writes docs/benchmarks.md atomically. This runs the
# real model and is unbounded (~2 h wall time), so it is a checkpoint/gate cost
# only: kept out of `test` and every test-m*/per-task target so `make test`
# stays fast.
bench: build/cobotron bench-genc ## Run the full benchmark; write docs/benchmarks.md (slow: ~2h, checkpoint only)
	@$(PY) -m tools.bench

# bench-genc (M7a task 3.1): translate the Hot_Program cobol/rmsnorm.cob to C
# with `cobc -C` (no assemble, no link) so the generated C shows how a COMPUTE
# over COMP-2 (C double) fields is emitted, then run the harness in --genc-only
# mode to select the COMP-2 COMPUTE fragment into build/genc/excerpt.txt and
# print its classification (inline C double ops vs GnuCOBOL decimal runtime
# calls). `-free -I cobol/copy` are the project free-format and include flags, so
# the free-format source parses and its COPY lines resolve. The generated C
# lands only under the git-ignored build/genc/; no .c is ever committed. Kept
# out of `test` and every test-m*/per-task target so `make test` stays fast.
bench-genc: ## Emit cobc -C for cobol/rmsnorm.cob and select the COMP-2 COMPUTE excerpt (no committed C)
	@mkdir -p $(GENC_DIR)
	$(COBC) -C -free -I cobol/copy -o $(GENC_DIR)/rmsnorm.c cobol/rmsnorm.cob
	@$(PY) -m tools.bench --genc-only

# bench-native (M7b task 7.5): the Microbenchmark (R11). tools.native_bench
# compiles the Float_Hot_Path -- a small program representative of the runtime's
# per-token scalar float math, all Covered_Statements -- twice (patched cobc +
# -fnative-float, and the stock system cobc), runs 5 timed runs of each after
# one discarded warm-up, and reports Speedup = stock median / patched median,
# passing when Speedup >= 20. It builds its own tiny programs (no model, no
# BLAS), so it does not depend on build/cobotron. The native build's rpath to
# the patched libcob is baked in at link time. Requires `make toolchain` (or
# `make toolchain-dev`) to have built the patched compiler; the stock cobc comes
# from PATH (override with STOCK_COBC). This runs twelve short builds+runs end to
# end, a CHECKPOINT-only cost kept out of `make test` and every per-task gate.
bench-native: ## Microbenchmark: Float_Hot_Path native vs stock, pass when the speedup is >= 20 (checkpoint only)
	@$(PY) -m tools.native_bench

# bench-m10 (M10 task 3.1): the M10 re-measurement. tools.bench_m10 classifies
# build/cobotron and build/cobotron-stock by their resolved libcob (ldd), times
# each on the Acceptance_Prompt at {nproc, 1}, confirms the acceptance ids on
# every run, and rewrites docs/benchmarks.md with the stock and patched rows and
# the M7a/M7b history kept verbatim. It refuses to write from a tree with
# uncommitted changes under cobol/, toolchain/, tools/, or tests/ (so the
# recorded commit always describes the measured binary and harness).
# build/cobotron is a prerequisite, so a changed runtime source relinks the
# patched binary first; build/cobotron-stock is deliberately NOT a prerequisite
# -- it is built in its own serial step (COBOL builds never run in parallel).
# Runs the real model (the stock build especially so, ~1 h), a checkpoint-only
# cost kept out of `make test` and every per-task gate, exactly like `make bench`.
bench-m10: build/cobotron ## Re-measure patched + stock on the Acceptance_Prompt; rewrite docs/benchmarks.md (slow, checkpoint only)
	@$(PY) -m tools.bench_m10

# bench-m10-long (M10 task 6.2): the Long_Prompt second scenario. tools.bench_m10
# --long measures only the Patched_Build on the fixed tools.bench.LONG_PROMPT (161
# prompt tokens in) bounded to 8 emitted tokens at 8 threads, confirms each rep
# emits the same 8 ids, and additively inserts/replaces the "## Long prompt
# (second scenario)" section in docs/benchmarks.md (the short-prompt section and
# the M7a/M7b history stay byte-for-byte unchanged). The stock long-prompt figure
# is quoted from M7a, not re-measured. Runs the real model (patched only, bounded
# to 8 tokens, a few minutes), a checkpoint-only cost kept out of `make test` and
# every per-task gate, like `make bench-m10`.
bench-m10-long: build/cobotron ## Measure the Long_Prompt patched scenario; add it to docs/benchmarks.md (patched-only, a few minutes, checkpoint only)
	@$(PY) -m tools.bench_m10 --long

# check-docs (M10 task 4.1): the documentation guard. tools.check_docs is a
# pure, fast, offline text check -- no model, no runtime, no network (R6.6) --
# that fails on a broken repository-relative README link or a tok/s number in
# README.md that docs/benchmarks.md does not back verbatim (R6.1-R6.4). It is in
# the M1 suite (scripts/run-tests.sh) so `make test` runs it; the real-run suite
# row is added in task 8.1, once README.md and docs/benchmarks.md are consistent.
check-docs: ## Guard README.md against docs/benchmarks.md: repo-relative links resolve, tok/s numbers backed (fast, offline)
	@$(PY) -m tools.check_docs

# test-m6: the end-to-end M6 gate (task 5.1). build/cobotron is a real
# prerequisite, so a changed runtime source relinks the binary before the gate
# runs and nothing rebuilds when the sources are unchanged. The script runs the
# model (one unbounded greedy acceptance decode plus two bounded temperature
# runs) with a fixed OPENBLAS_NUM_THREADS, so this is a checkpoint-level target,
# not a per-task test. On any failed check the script names it and exits
# non-zero, which aborts the recipe before the success echo; the final
# `M6 TESTS: all passed` line prints only when every check passed.
test-m6: build/cobotron ## Run the end-to-end M6 gate: greedy acceptance, determinism, budget, bad args
	@bash tests/integration/m6-gate.sh
	@echo "M6 TESTS: all passed"

# test-m8-args (M8 task 4.1): the fast argument-surface gate for the M8 UI
# flags --theme and --no-color. build/cobotron is a real prerequisite, so a
# changed cobol/cobotron.cob relinks the binary before the gate runs. Every
# case validates arguments only (or fails the instant open of a bogus tokenizer
# path), so this never loads the model and stays well under a second -- a
# genuine per-task gate, unlike the model-running test-m6 checkpoint.
test-m8-args: build/cobotron ## Per-task gate: --theme / --no-color arg validation (fast, no model load)
	@bash tests/integration/m8-args.sh

# The M8 Plain_Mode integration checkpoint (task 5). Unlike test-m8-args, these
# three scripts RUN THE MODEL (a short bounded Plain_Mode decode each), so they
# are a checkpoint cost, not a per-task gate -- the design's "keeping it fast"
# rule keeps model runs out of per-task gates. build/cobotron is a real
# prerequisite of each (a changed runtime source relinks the binary before the
# checkpoint runs); test-m8-byte-parity also needs build/tok-cli for the
# all-at-once reference detokenization. Each script owns its pass line; the
# aggregate test-m8-plain runs all three via SUBMAKE, collecting failures, and
# prints M8-PLAIN TESTS: all passed only when every one passes.
test-m8-stream: build/cobotron ## Checkpoint: Plain_Mode answer streams in more than one flushed chunk (R17.1)
	@bash tests/integration/m8-stream.sh

test-m8-byte-parity: build/cobotron build/tok-cli ## Checkpoint: Plain_Mode stdout equals the all-at-once detokenization (R17.2, R7.6)
	@bash tests/integration/m8-byte-parity.sh

test-m8-no-color: build/cobotron ## Checkpoint: --no-color stdout carries no ESC (0x1B) byte (R17.3)
	@bash tests/integration/m8-no-color.sh

test-m8-plain: ## Checkpoint: run the three Plain_Mode model checks; final line M8-PLAIN TESTS: all passed
	@failed=""; \
	for t in test-m8-stream test-m8-byte-parity test-m8-no-color; do \
	    "$(SUBMAKE)" -s --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	if [ -n "$$failed" ]; then \
	    echo "M8-PLAIN TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M8-PLAIN TESTS: all passed"

# test-m8-launch-checks (M8 task 6.1): the fast launcher environment-check gate.
# It exercises the four refusals the launcher (scripts/cobotron-tui.sh) performs
# before starting the binary -- missing/bogus binary, missing model file, stdout
# not a terminal -- plus a bash -n syntax check. It runs each check in a
# throwaway sandbox copy of the launcher, so it needs neither build/cobotron nor
# the git-ignored model files and stays well under a second: no model, no build.
test-m8-launch-checks: ## Per-task gate: launcher environment checks (fast, no model, no build)
	@bash tests/integration/m8-launch-checks.sh

# The M8 TUI-under-a-pty integration checkpoint (task 8.6). Like the Plain_Mode
# checkpoint these RUN THE MODEL under a real pseudo-terminal, so they are a
# checkpoint cost, not a per-task gate. build/cobotron is a real prerequisite of
# each (a changed runtime source relinks the binary before the checkpoint runs);
# test-m8-wrap also needs build/tok-cli for the all-at-once reference
# detokenization, and test-m8-launch-kill drives scripts/cobotron-tui.sh. Each
# script owns its pass line; the aggregate test-m8-tui-checks runs all three via
# SUBMAKE, collecting failures, and prints M8-TUI-CHECKS TESTS: all passed only
# when every one passes (R18.12).
test-m8-wrap: build/cobotron build/tok-cli ## Checkpoint: TUI word-wrap at 40 cols -- no line over 39, no word split (R17.4)
	@bash tests/integration/m8-wrap.sh

test-m8-tui: build/cobotron ## Checkpoint: TUI under a pty -- banner, no staircase, /new, exit, cursor reset (R18.1-R18.11)
	@bash tests/integration/m8-tui.sh

test-m8-launch-kill: build/cobotron ## Checkpoint: launcher restores the terminal after the binary is killed (R18.2)
	@bash tests/integration/m8-launch-kill.sh

test-m8-tui-checks: ## Checkpoint: run the three TUI/pty model checks; final line M8-TUI-CHECKS TESTS: all passed
	@failed=""; \
	for t in test-m8-wrap test-m8-tui test-m8-launch-kill; do \
	    "$(SUBMAKE)" -s --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	if [ -n "$$failed" ]; then \
	    echo "M8-TUI-CHECKS TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M8-TUI-CHECKS TESTS: all passed"

# test-m8 (M8 task 9): the end-to-end M8 milestone gate. It first builds
# build/cobotron and every M8 driver and harness, one at a time through SUBMAKE
# (never a parallel COBOL build), each rule using the temp-name-then-rename
# discipline (R18.5); a build failure aborts before any check runs. It then runs
# the three M8 COBOL unit drivers (Output_Router, Streamer, TUI), the three M8
# property tests at the FULL profile (COBOTRON_PBT=full -- the gate profile, not
# the per-task fast one; Properties 1-5 Streamer, 6-7 Router, 8 TU-STATUS), the
# FFI audit (proving M8 added no new foreign call, the no-new-call constraint),
# and all six model/pty integration checks via the test-m8-plain (streaming,
# byte parity, no-colour) and test-m8-tui-checks (word-wrap, TUI-under-a-pty,
# launcher-kill) aggregates. It collects every failure and fails if any single
# check fails (R18.4), printing M8 TESTS: all passed only when every one passed.
# The integration checks run the model under a real pseudo-terminal, so this is
# a gate cost, never a per-task target.
test-m8: ## Full M8 gate: drivers, full properties, FFI audit, plain + TUI pty checks
	@for b in build/cobotron build/test-output-router build/test-streamer build/test-tui \
	          build/output-router-harness build/streamer-harness build/tui-harness build/tok-cli; do \
	    "$(SUBMAKE)" -s --no-print-directory $$b || { echo "M8 TESTS: FAILED: build $$b"; exit 1; }; \
	done
	@failed=""; \
	for t in test-output-router test-streamer test-tui; do \
	    "$(SUBMAKE)" -s --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	for d in test_router_props test_streamer_props test_status_props; do \
	    COBOTRON_PBT=full $(PY) tests/python/$$d.py || failed="$$failed $$d"; \
	done; \
	"$(SUBMAKE)" -s --no-print-directory test-ffi-audit || failed="$$failed test-ffi-audit"; \
	"$(SUBMAKE)" --no-print-directory test-m8-plain || failed="$$failed test-m8-plain"; \
	"$(SUBMAKE)" --no-print-directory test-m8-tui-checks || failed="$$failed test-m8-tui-checks"; \
	if [ -n "$$failed" ]; then \
	    echo "M8 TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M8 TESTS: all passed"

# test-m8b-screenmodel (M8b task 5.1): the scroll-region-aware terminal screen
# model and its self-test. tests/python/m8b_screen.py is the reusable model the
# six M8b pty checks (task 5.2) read their grid off; this driver feeds it a
# hand-written full-screen transcript (alt-screen, pinned header with CUP,
# DECSTBM region, scrolling conversation) and asserts the reconstructed grid.
# Pure Python, no model and no COBOL build, so it is a sub-second per-task gate.
test-m8b-screenmodel: ## Per-task gate: M8b terminal screen model self-test (fast, no model)
	@$(PY) tests/python/test_m8b_screenmodel.py

# The six M8b full-screen pty checks (task 5.2). Each RUNS THE MODEL under a real
# pseudo-terminal with its own 180-second watchdog, so they are a checkpoint
# cost, not a per-task gate. build/cobotron is a real prerequisite of each (a
# changed runtime source relinks the binary before the check runs);
# test-m8b-launcher-kill also drives scripts/cobotron-tui.sh. Each shell wrapper
# owns its own `<NAME> TESTS: all passed` line; the aggregate test-m8b below runs
# all six via SUBMAKE, collecting failures. Each check first proves its
# assertions FAIL on a pre-feature transcript (the m8a task 8.6 prove-it-bites
# rule) before requiring the real capture to pass.
test-m8b-pinned-header: build/cobotron ## Checkpoint: logo pinned + centered across two answers (R12.1, R12.2)
	@bash tests/integration/m8b-pinned-header.sh

test-m8b-live-panel: build/cobotron ## Checkpoint: live stats panel rewritten >= 2 distinct times during one answer (R12.3)
	@bash tests/integration/m8b-live-panel.sh

test-m8b-scroll-region: build/cobotron ## Checkpoint: DECSTBM set before first answer, conversation inside the region (R12.4)
	@bash tests/integration/m8b-scroll-region.sh

test-m8b-teardown: build/cobotron ## Checkpoint: normal exit leaves alt screen, resets region, restores cursor (R12.5)
	@bash tests/integration/m8b-teardown.sh

test-m8b-launcher-kill: build/cobotron ## Checkpoint: launcher restores the full-screen state after a kill (R12.6)
	@bash tests/integration/m8b-launcher-kill.sh

test-m8b-no-colour: build/cobotron ## Checkpoint: --no-color pty run writes no ESC byte (R12.7, R10.2, R6.3)
	@bash tests/integration/m8b-no-colour.sh

# test-m8b-router-scan (task 5.2): the router-invariant source scan. Pure Python,
# no model and no build, so it is a sub-second check: it reads every cobol/*.cob
# except the Output_Router and fails if any holds an escape byte or an M8b escape
# literal (R6.1, R6.2, R6.5, R6.7). It does not scan the launcher.
test-m8b-router-scan: ## Check: no escape byte / M8b escape literal outside the Output_Router (R6.7)
	@$(PY) tests/python/test_m8b_router_scan.py

# test-m8b (task 5.2): the M8b_Gate. Builds build/cobotron once, then runs all
# six model/pty checks, the router-invariant scan, and the FFI audit (proving
# M8b added no new foreign call, R5.2/R5.3), one at a time through SUBMAKE (never
# a parallel COBOL build), collecting every failure and failing if any one fails
# (R12.9). The pty checks run the model under a real pseudo-terminal, so this is
# a checkpoint/gate cost, not a per-task target. Prints M8B TESTS: all passed
# only when every check passed.
test-m8b: ## Full M8b gate: six full-screen pty checks + router-invariant scan + FFI audit
	@"$(SUBMAKE)" -s --no-print-directory build/cobotron \
	    || { echo "M8B TESTS: FAILED: build build/cobotron"; exit 1; }
	@failed=""; \
	for t in test-m8b-pinned-header test-m8b-live-panel test-m8b-scroll-region \
	         test-m8b-teardown test-m8b-launcher-kill test-m8b-no-colour; do \
	    "$(SUBMAKE)" --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	"$(SUBMAKE)" -s --no-print-directory test-m8b-router-scan || failed="$$failed router-scan"; \
	"$(SUBMAKE)" -s --no-print-directory test-ffi-audit || failed="$$failed ffi-audit"; \
	if [ -n "$$failed" ]; then \
	    echo "M8B TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M8B TESTS: all passed"

# test-install-smoke (M9 task 2.1): optional convenience wrapper over the
# stubbed install smoke test, mirroring the test-m8b-* wrappers. It does NOT
# participate in the `make test` final-line chain; the smoke test runs inside
# the M1 suite via the run-tests.sh TESTS row.
test-install-smoke: ## Run the stubbed install.sh smoke test (fast, offline)
	@bash tests/integration/install-cases.sh

# test-install (M9 task 2.3): the opt-in live end-to-end install acceptance
# target. It runs the REAL ./install.sh end to end -- no stub, no MAKE override
# -- so make bootstrap, download, convert, and build/cobotron all run for real.
# It is NOT in the `make test` chain and is the only test permitted network
# access and real time. Each status is checked explicitly (no recipe-wide
# set -e), matching the aggregate test-m* recipes: a non-zero install.sh exit
# fails the target, and on a zero exit build/cobotron must exist and be
# executable. $$? / $$ are escaped so make leaves them for the shell.
test-install: ## Live end-to-end: run the real ./install.sh, assert build/cobotron is built
	@./install.sh || { echo "INSTALL-LIVE TESTS: FAILED (install.sh exit $$?)"; exit 1; }
	@[ -x build/cobotron ] || { echo "INSTALL-LIVE TESTS: FAILED (build/cobotron missing or not executable)"; exit 1; }
	@echo "INSTALL-LIVE TESTS: all passed"

# test-m8c-cursor-colour (M8c task 6.4): the green-cursor pty check. RUNS THE
# MODEL under a real pseudo-terminal (its own 180-second watchdog lives in the
# ModelPty harness), so it is a checkpoint cost, not a per-task gate.
# build/cobotron is a real prerequisite (a changed runtime source relinks the
# binary before the check runs). A colour-on run asserts the OSC-12 set is
# written while running and the OSC-112 reset on teardown (R10.5); a --no-color
# run asserts neither OSC sequence and no ESC byte at all (R10.6). First proves
# the set/reset assertions FAIL on a task-4.3-reverted capture (prove-it-bites).
test-m8c-cursor-colour: build/cobotron ## Checkpoint: green cursor set while running, reset on teardown; none under --no-color (R10.5, R10.6)
	@bash tests/integration/m8c-cursor-colour.sh

# test-m8c-ctrl-c (M8c task 6.5): the Ctrl-C clean-teardown pty check. RUNS THE
# MODEL under a real pseudo-terminal, driving scripts/cobotron-tui.sh with the
# pty slave as the child's controlling terminal so a written INTR byte (0x03)
# becomes a real keyboard Ctrl-C (its own 180-second watchdog lives in the
# ModelPty harness), so it is a checkpoint cost, not a per-task gate.
# build/cobotron is a real prerequisite (a changed runtime source relinks the
# binary before the check runs). After Ctrl-C the check asserts the launcher
# trap left the terminal clean -- main screen (ESC[?1049l), scroll reset
# (ESC[r), Default_Cursor (ESC[0 q), cursor-colour reset (ESC]112), cooked+echo
# -- and that neither the capture nor the binary's stderr holds a GnuCOBOL abort
# message, proving the clean launcher-trap exit rather than a runtime abort
# (R10.3, R10.4, R6.2). First proves the clean-teardown assertions FAIL on an
# isig-reverted (no-SIGINT) capture (prove-it-bites).
test-m8c-ctrl-c: build/cobotron ## Checkpoint: Ctrl-C under the launcher quits with a clean terminal teardown (R10.3, R10.4, R6.2)
	@bash tests/integration/m8c-ctrl-c.sh

# test-m8c (M8c task 7): the M8c checkpoint / milestone gate (the M8c_Gate). It
# builds build/cobotron once up front, one at a time (never a parallel COBOL
# build), then runs every M8c check through SUBMAKE, collecting failures and
# failing if any one fails: the six M8b full-screen pty checks (migrated to the
# three-row header geometry), the two new M8c pty checks (green cursor, Ctrl-C),
# the migrated M8a TUI pty check, the router-invariant scan (now covering the new
# OSC bytes, R10.7), the FFI audit (proving the stty-string edit added no foreign
# call and no PF- entry, R10.7), the layout and router property tests at the FULL
# profile (COBOTRON_PBT=full -- Property 1 centering and Property 2 cursor-colour
# gating), and the Plain_Mode byte-parity check (Property 3 / R10.8). The pty and
# property checks run the model under a real pseudo-terminal at the full profile,
# so this is a checkpoint/gate cost, never a per-task target. Prints
# M8C TESTS: all passed only when every check passed.
test-m8c: ## Full M8c gate: migrated M8b pty checks + green cursor + Ctrl-C + M8a TUI + router scan + FFI audit + full properties + byte parity
	@"$(SUBMAKE)" -s --no-print-directory build/cobotron \
	    || { echo "M8C TESTS: FAILED: build build/cobotron"; exit 1; }
	@failed=""; \
	for t in test-m8b-pinned-header test-m8b-live-panel test-m8b-scroll-region \
	         test-m8b-teardown test-m8b-launcher-kill test-m8b-no-colour \
	         test-m8c-cursor-colour test-m8c-ctrl-c test-m8-tui; do \
	    "$(SUBMAKE)" --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	"$(SUBMAKE)" -s --no-print-directory test-m8b-router-scan || failed="$$failed router-scan"; \
	"$(SUBMAKE)" -s --no-print-directory test-ffi-audit || failed="$$failed ffi-audit"; \
	for d in test_m8b_layout_props test_m8b_router_props; do \
	    COBOTRON_PBT=full $(PY) tests/python/$$d.py || failed="$$failed $$d"; \
	done; \
	"$(SUBMAKE)" -s --no-print-directory test-m8-byte-parity || failed="$$failed test-m8-byte-parity"; \
	if [ -n "$$failed" ]; then \
	    echo "M8C TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M8C TESTS: all passed"

# test-m8d-prompt-intensity (M8d task 2.1 driver, task 3.1 wiring): the M8d
# echoed-prompt-intensity pty check. RUNS THE MODEL under a real pseudo-terminal
# (its own 180-second watchdog lives in the ModelPty harness the driver reuses),
# so it is a checkpoint cost, not a per-task gate. build/cobotron is a real
# prerequisite (a changed runtime source relinks the binary before the check
# runs). A colour-on run asserts the USER: and COBOTRON: labels are in the Bright
# SGR (Intensity 3) and the echoed query text is in the same Normal SGR
# (Intensity 2) the answer opens at (R3.1-R3.4, R8.5). Prints
# M8D-PROMPT-INTENSITY TESTS: all passed on success.
test-m8d-prompt-intensity: build/cobotron ## Checkpoint: echoed prompt at the answer's Normal intensity, labels Bright (R3.1-R3.4, R8.5)
	@bash tests/integration/m8d-prompt-intensity.sh

# test-m8d (M8d task 3.1): the M8d_Gate (R8.7, R8.8). It builds build/cobotron
# once up front, one at a time (never a parallel COBOL build), then runs every
# M8d check through SUBMAKE, collecting failures and failing if any one fails:
# the six M8b full-screen pty checks (migrated to the eight-row header geometry),
# the two M8c pty checks (green cursor, Ctrl-C), the migrated M8a TUI pty check,
# the new prompt-intensity pty check, the router-invariant scan (every escape
# byte still only in cobol/output-router.cob, launcher not scanned, R7.6), the
# FFI audit (M8d added no foreign call and no PF-/BL- entry, R7.7), the layout
# and router property tests at the FULL profile (COBOTRON_PBT=full -- Property 1
# centering and Property 2 scroll bounds), and the Plain_Mode byte-parity check
# (Property 3). The pty and property checks run the model under a real
# pseudo-terminal at the full profile, so this is a checkpoint/gate cost, never a
# per-task target. Prints M8D TESTS: all passed only when every check passed.
test-m8d: ## Full M8d gate: migrated M8b pty checks + M8c cursor/Ctrl-C + M8a TUI + prompt intensity + router scan + FFI audit + full properties + byte parity
	@for b in build/cobotron build/tui-layout-harness build/output-router-harness; do \
	    "$(SUBMAKE)" -s --no-print-directory $$b \
	        || { echo "M8D TESTS: FAILED: build $$b"; exit 1; }; \
	done
	@failed=""; \
	for t in test-m8b-pinned-header test-m8b-live-panel test-m8b-scroll-region \
	         test-m8b-teardown test-m8b-launcher-kill test-m8b-no-colour \
	         test-m8c-cursor-colour test-m8c-ctrl-c test-m8-tui \
	         test-m8d-prompt-intensity; do \
	    "$(SUBMAKE)" --no-print-directory $$t || failed="$$failed $$t"; \
	done; \
	"$(SUBMAKE)" -s --no-print-directory test-m8b-router-scan || failed="$$failed router-scan"; \
	"$(SUBMAKE)" -s --no-print-directory test-ffi-audit || failed="$$failed ffi-audit"; \
	for d in test_m8b_layout_props test_m8b_router_props; do \
	    COBOTRON_PBT=full $(PY) tests/python/$$d.py || failed="$$failed $$d"; \
	done; \
	"$(SUBMAKE)" -s --no-print-directory test-m8-byte-parity || failed="$$failed test-m8-byte-parity"; \
	if [ -n "$$failed" ]; then \
	    echo "M8D TESTS: FAILED:$$failed"; \
	    exit 1; \
	fi; \
	echo "M8D TESTS: all passed"

build/test-toolchain: tests/cobol/test-toolchain.cob
	@mkdir -p $(@D)
	$(COBC) $(COBFLAGS) -o $@ $< -lopenblas

# Compile to a temp name and rename only on success, and drop any stale binary
# first, so a cobc failure leaves no stale or partial build/test-blas behind.
build/test-blas: cobol/blas.cob tests/cobol/test-blas.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-blas.cob cobol/blas.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/test-platform: cobol/platform.cob tests/cobol/test-platform.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-platform.cob cobol/platform.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# Property-test harnesses (task 7.1): thin drivers the Python property tests
# drive. Each depends only on its wrapper and its own source, so touching one
# wrapper recompiles only its harness. Same temp-name-then-rename discipline as
# the gate drivers, so a cobc failure leaves no stale or partial binary.
build/blas-harness: cobol/blas.cob tests/cobol/blas-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/blas-harness.cob cobol/blas.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/platform-harness: cobol/platform.cob tests/cobol/platform-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/platform-harness.cob cobol/platform.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# The canonical-order copybook is generated from the Python layout, so it
# rebuilds only when tools.weight_format, tools.constants, or the generator
# itself changes, never on an unrelated edit.
cobol/copy/canonical-order.cpy: tools/weight_format.py tools/constants.py tools/gen_canonical_cpy.py
	@mkdir -p $(@D)
	$(PY) -m tools.gen_canonical_cpy > $@

# The two generated M4 fixture copybooks, each derived from its committed JSON
# fixture by its own generator. A generated copybook rebuilds only when its JSON
# or its generator changes, never on an unrelated edit, the same idiom as
# canonical-order.cpy above.
cobol/copy/tokenizer-fixture.cpy: tests/fixtures/tokenizer-cases.json tools/gen_tokenizer_fixture_cpy.py
	@mkdir -p $(@D)
	$(PY) -m tools.gen_tokenizer_fixture_cpy > $@

cobol/copy/acceptance-ids.cpy: tests/fixtures/acceptance.json tools/gen_acceptance_ids_cpy.py
	@mkdir -p $(@D)
	$(PY) -m tools.gen_acceptance_ids_cpy > $@

# The M4 tokenizer binaries. Each depends on the four tokenizer programs, the
# platform wrapper, the shared copybook and its own driver; build/test-tokenizer
# also depends on the two generated fixture copybooks it COPYs. A copybook or
# program change recompiles only the binaries that use it, and an unchanged
# input triggers no rebuild. Same temp-name-then-rename discipline as the M2/M3
# gate drivers (R15.2, R15.4): compile to $@.tmp, rename only on success, and
# drop any stale binary first, so a cobc failure leaves no stale or partial
# binary a later run could execute. No -lopenblas: M4 links no BLAS.
build/test-tokenizer: $(TOK_SOURCES) $(TOK_COPY) cobol/copy/tokenizer-fixture.cpy cobol/copy/acceptance-ids.cpy tests/cobol/test-tokenizer.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-tokenizer.cob $(TOK_SOURCES) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/test-chat-sys: the M6 TK-CHAT-SYS parity test (task 3.1). Links the
# four tokenizer programs and the platform wrapper (TOK_SOURCES), exactly like
# build/test-tokenizer, with no BLAS and no -lopenblas (M4/M6 tokenizer code
# touches no float math). The shared tokenizer copybook (TOK_COPY =
# cobol/copy/tokenizer.cpy, now carrying the additive TK-SYS records) and the
# generated acceptance-ids copybook the driver COPYs are prerequisites, so a
# copybook or program change (the tokenizer.cpy edit of this task included)
# recompiles the binary. Same temp-name-then-rename discipline as the other
# tokenizer binaries, so a cobc failure leaves no stale or partial binary.
build/test-chat-sys: $(TOK_SOURCES) $(TOK_COPY) cobol/copy/acceptance-ids.cpy tests/cobol/test-chat-sys.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-chat-sys.cob $(TOK_SOURCES) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/tok-cli: $(TOK_SOURCES) $(TOK_COPY) tests/cobol/tok-cli.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/tok-cli.cob $(TOK_SOURCES) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/tokenizer-harness: $(TOK_SOURCES) $(TOK_COPY) tests/cobol/tokenizer-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/tokenizer-harness.cob $(TOK_SOURCES) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# The M3 loader binaries. Each depends on the loader, the two wrappers, the
# three copybooks, and its own driver; a copybook or wrapper change recompiles
# only these, and an unchanged source triggers no rebuild. Same
# temp-name-then-rename discipline as the M2 gate drivers, so a cobc failure
# leaves no stale or partial binary behind.
build/test-weight-loader: $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/test-weight-loader.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-weight-loader.cob $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/test-query-projection: $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/test-query-projection.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-query-projection.cob $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/weight-loader-harness: $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/weight-loader-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/weight-loader-harness.cob $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# M5 forward-pass build rules.
#
# Object modules: compile each runtime operator to its own .o (cobc -c, no -x)
# so a change to one operator's source or a shared copybook recompiles only that
# object, and an unchanged source triggers no recompile (R13.6, R13.7). The .o is
# a GnuCOBOL module with no main(); the executables below supply the single
# main() by compiling their main .cob source in the -x link step.
build/obj/%.o: cobol/%.cob $(FW_COPY)
	@mkdir -p $(@D)
	$(COBC) -c $(OBJ_COBFLAGS) -o $@ $<

# build/obj/sampler.o: the pure-COBOL Sampler object (M6 task 1.1). An explicit
# rule overriding the generic build/obj/%.o pattern so it depends on the sampler
# source and its copybook only (not $(FW_COPY)); a sampler edit then recompiles
# only this object, and build/cobotron's later link (M6 task 4.3) sees a
# sampler-only recompile. Compiled with OBJ_COBFLAGS (no -x), a GnuCOBOL module
# object like the M5 operators; the single main() is supplied by the -x link
# step of whatever executable includes it.
build/obj/sampler.o: cobol/sampler.cob cobol/copy/sampler.cpy
	@mkdir -p $(@D)
	$(COBC) -c $(OBJ_COBFLAGS) -o $@ $<

# build/obj/output-router.o: the M8 Output_Router object module (task 1.1). An
# explicit rule overriding the generic build/obj/%.o pattern so it depends on
# the router source and the two shared UI copybooks only (not $(FW_COPY)); a
# router or ui-state/ui-args edit then recompiles only this object. Compiled
# with OBJ_COBFLAGS (no -x), a GnuCOBOL module object like the M5 operators; the
# single main() is supplied by the -x link step of whatever executable includes
# it (build/test-output-router here, build/cobotron in M8 task 4.3).
build/obj/output-router.o: cobol/output-router.cob cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy
	@mkdir -p $(@D)
	$(COBC) -c $(OBJ_COBFLAGS) -o $@ $<

# build/obj/streamer.o: the M8 Streamer object module (task 2.1). An explicit
# rule overriding the generic build/obj/%.o pattern so it depends on the
# streamer source and the two shared UI copybooks only (not $(FW_COPY)); a
# streamer or ui-state/ui-args edit then recompiles only this object. Compiled
# with OBJ_COBFLAGS (no -x), a GnuCOBOL module object like the M5 operators; the
# single main() is supplied by the -x link step of whatever executable includes
# it (build/test-streamer here, build/cobotron in M8 task 4.3).
build/obj/streamer.o: cobol/streamer.cob cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy
	@mkdir -p $(@D)
	$(COBC) -c $(OBJ_COBFLAGS) -o $@ $<

# build/obj/tui.o: the M8 TUI object module (task 3.1). An explicit rule
# overriding the generic build/obj/%.o pattern so it depends on the TUI source
# and the UI copybooks it COPYs (the shared state, the OR-WRITE argument record,
# and the static banner data) only; a TUI or copybook edit then recompiles only
# this object. Compiled with OBJ_COBFLAGS (no -x), a GnuCOBOL module object like
# the M5 operators; the single main() is supplied by the -x link step of
# whatever executable includes it (build/test-tui here, build/cobotron in M8
# task 4.3). The TUI calls BL-THREAD-COUNT (a COBOL CALL to the BLAS wrapper),
# so the executables that include this object also link cobol/blas.cob.
build/obj/tui.o: cobol/tui.cob cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/copy/banner.cpy
	@mkdir -p $(@D)
	$(COBC) -c $(OBJ_COBFLAGS) -o $@ $<

# The four M4 tokenizer programs build/cobotron links so cobol/cobotron.cob can
# CALL TK-LOAD / TK-CHAT / TK-CHAT-SYS / TK-DECODE (M6 task 4.2): TOK_SOURCES
# without cobol/platform.cob, which build/cobotron already links exactly once
# via WL_SOURCES. Listing the four here (and not platform.cob, blas.cob or
# weight-loader.cob, which stay in WL_SOURCES) keeps each library-reaching
# program a single link input, so there is no duplicate symbol.
COBOTRON_TOK := $(filter-out cobol/platform.cob,$(TOK_SOURCES))

# build/cobotron: the M5/M6 run unit. cobol/cobotron.cob is the main (compiled
# by the -x link step), linked with the seven operator objects (FW_OBJECTS) so
# all seven runtime programs are registered in build/cobotron (R13.2), the
# pure-COBOL Sampler object (build/obj/sampler.o, so the Generator can CALL
# SM-SEED / SM-SAMPLE, M6 task 4.3), plus the M3 loader and the two FFI wrappers
# it reaches (WL_SOURCES = weight-loader, platform, blas), the four M4 tokenizer
# programs (COBOTRON_TOK, so the CLI can build and decode the prompt), and
# -lopenblas. No C source among the inputs (R13.1); the Sampler adds no library
# (it is pure COBOL). platform.cob, blas.cob and weight-loader.cob each appear
# once (via WL_SOURCES) and sampler.o once, so there is no duplicate symbol.
# cobol/copy/sampler.cpy is a prerequisite so a sampler.cpy edit relinks the
# binary. cobol/copy/ui-state.cpy is a prerequisite too (M8 task 4.2): the main
# program COPYs the shared UI-STATE EXTERNAL record, so an edit to that copybook
# relinks the binary. M8 task 4.3 adds $(M8_OBJECTS) -- the Output_Router,
# Streamer and TUI object modules -- so cobol/cobotron.cob can CALL ST-BEGIN /
# ST-FEED / ST-END / ST-ABORT and OR-CLOSE. Each of the three is linked exactly
# once; they reach the OS only through PF-FLUSH (platform.cob) and the TUI
# through BL-THREAD-COUNT (blas.cob), both already linked once via WL_SOURCES,
# so no library symbol is duplicated. Same temp-name-then-rename discipline as
# the M2/M3/M4 binaries: compile to $@.tmp, rename only on success, drop any
# stale binary first, so a cobc failure leaves no stale or partial binary behind.
build/cobotron: cobol/cobotron.cob $(FW_OBJECTS) $(FW_COPY) build/obj/sampler.o cobol/copy/sampler.cpy cobol/copy/ui-state.cpy $(M8_OBJECTS) $(WL_SOURCES) $(WL_COPYBOOKS) $(COBOTRON_TOK) $(TOK_COPY)
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp cobol/cobotron.cob $(FW_OBJECTS) build/obj/sampler.o $(M8_OBJECTS) $(WL_SOURCES) $(COBOTRON_TOK) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# --- M10 stock build (task 3.1) ---------------------------------------------
# build/cobotron-stock mirrors the build/cobotron link line but forces the
# system compiler and writes its output and its object modules to a SEPARATE
# tree (build/cobotron-stock and build/obj-stock/), so building it leaves the
# patched binary build/cobotron and its objects under build/obj/ byte-for-byte
# untouched -- the M10 separate-output invariant that assert_patched_undisturbed
# re-checks at measure time. It forces the stock compiler regardless of whether
# the patched toolchain is present: STOCK_COBC is the system cobc, with no
# -fnative-float and no libcob rpath (so it links the system libcob, which is
# how tools.bench_m10 classifies it as the Stock_Build). It is built once,
# serially, by `make build/cobotron-stock` before `make bench-m10`, and is
# deliberately NOT a prerequisite of bench-m10 (COBOL builds never run in
# parallel, steering).
STOCK_OBJ_DIR      := build/obj-stock
STOCK_COBC         := cobc
STOCK_COBFLAGS     := -x -free -fstatic-call -I cobol/copy
STOCK_OBJ_COBFLAGS := -free -fstatic-call -I cobol/copy
# One stock object per runtime operator, plus the Sampler and the three M8 UI
# objects, all under build/obj-stock/ (never build/obj/).
FW_OBJECTS_STOCK := $(patsubst cobol/%.cob,$(STOCK_OBJ_DIR)/%.o,$(FW_SOURCES))
M8_OBJECTS_STOCK := $(STOCK_OBJ_DIR)/output-router.o $(STOCK_OBJ_DIR)/streamer.o $(STOCK_OBJ_DIR)/tui.o
STOCK_OBJECTS    := $(FW_OBJECTS_STOCK) $(STOCK_OBJ_DIR)/sampler.o $(M8_OBJECTS_STOCK)

# Stock module objects under build/obj-stock/. A pattern rule scoped to that
# directory, so it never overlaps the patched build/obj/%.o rule; compiled with
# the system cobc and the no-main module flags (OBJ_COBFLAGS without -x), the
# single main() comes from the -x link step below. FW_COPY is a prerequisite so
# a shared-copybook edit rebuilds these too.
$(STOCK_OBJ_DIR)/%.o: cobol/%.cob $(FW_COPY)
	@mkdir -p $(@D)
	$(STOCK_COBC) -c $(STOCK_OBJ_COBFLAGS) -o $@ $<

# build/cobotron-stock: the stock-compiler twin of build/cobotron. Links the
# same main (cobol/cobotron.cob), the stock operator/sampler/M8 objects
# (STOCK_OBJECTS, under build/obj-stock/), the M3 loader and FFI wrappers
# (WL_SOURCES), the four M4 tokenizer programs (COBOTRON_TOK), and -lopenblas --
# identical structure to build/cobotron, only with STOCK_COBC/STOCK_COBFLAGS and
# the separate object tree. It never names build/obj/ or build/cobotron, so the
# patched build stays byte-untouched. Same temp-name-then-rename discipline, so
# a cobc failure leaves no stale or partial binary behind.
build/cobotron-stock: cobol/cobotron.cob $(STOCK_OBJECTS) $(FW_COPY) cobol/copy/sampler.cpy cobol/copy/ui-state.cpy $(WL_SOURCES) $(WL_COPYBOOKS) $(COBOTRON_TOK) $(TOK_COPY)
	@mkdir -p $(@D)
	@rm -f $@
	$(STOCK_COBC) $(STOCK_COBFLAGS) -o $@.tmp cobol/cobotron.cob $(STOCK_OBJECTS) $(WL_SOURCES) $(COBOTRON_TOK) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# The four per-operator test drivers, the Stage_Dumper and the property harness.
# Each links the operator objects, the M3 loader and wrappers it calls through,
# and its own driver source (the driver is the main), with the same
# temp-name-then-rename discipline. A changed operator recompiles only its object
# (above) and relinks only these; an unchanged input triggers no rebuild.
build/test-rmsnorm: $(FW_OBJECTS) $(FW_COPY) $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/test-rmsnorm.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-rmsnorm.cob $(FW_OBJECTS) $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/test-rope: $(FW_OBJECTS) $(FW_COPY) $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/test-rope.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-rope.cob $(FW_OBJECTS) $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/test-attention: $(FW_OBJECTS) $(FW_COPY) $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/test-attention.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-attention.cob $(FW_OBJECTS) $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/test-ffn: $(FW_OBJECTS) $(FW_COPY) $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/test-ffn.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-ffn.cob $(FW_OBJECTS) $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# test-header-scalars exercises only the M3 loader accessor, so it links the
# loader and wrappers (WL_SOURCES) and its own driver, not the operator objects.
build/test-header-scalars: $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/test-header-scalars.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-header-scalars.cob $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# The Stage_Dumper is test-only (never in the build/cobotron source list, R9.7)
# and COPYs the generated acceptance-ids copybook, so that is a prerequisite too.
build/forward-dump: $(FW_OBJECTS) $(FW_COPY) $(WL_SOURCES) $(WL_COPYBOOKS) cobol/copy/acceptance-ids.cpy tests/cobol/forward-dump.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/forward-dump.cob $(FW_OBJECTS) $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

build/forward-harness: $(FW_OBJECTS) $(FW_COPY) $(WL_SOURCES) $(WL_COPYBOOKS) tests/cobol/forward-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/forward-harness.cob $(FW_OBJECTS) $(WL_SOURCES) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/sampler-harness: the thin probe the sampler property tests drive on
# constructed logit vectors (M6 task 1.1). The Sampler is pure COBOL, so this
# links its driver source and cobol/sampler.cob only, with no BLAS and no
# platform wrapper. The copybook is a prerequisite so a sampler.cpy edit
# recompiles the harness. Same temp-name-then-rename discipline as the other
# drivers, so a cobc failure leaves no stale or partial binary behind.
build/sampler-harness: cobol/sampler.cob cobol/copy/sampler.cpy tests/cobol/sampler-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/sampler-harness.cob cobol/sampler.cob || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/test-sampler: the Sampler COBOL unit test (M6 task 1.6), which drives
# SAMPLER on constructed logits with no model. The Sampler is pure COBOL, so
# this links its driver source and cobol/sampler.cob only, with no BLAS and no
# platform wrapper, exactly like build/sampler-harness above. The copybook is a
# prerequisite so a sampler.cpy edit recompiles the test. Same
# temp-name-then-rename discipline, so a cobc failure leaves no stale or partial
# binary behind.
build/test-sampler: cobol/sampler.cob cobol/copy/sampler.cpy tests/cobol/test-sampler.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-sampler.cob cobol/sampler.cob || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/test-output-router: the M8 Output_Router unit driver (task 1.1). Links
# the router object module and the M2 platform wrapper (for PF-MAP-FILE, which
# the driver uses to read back the bytes it captured to a temp file) plus its
# own driver source (the main, via -x). No BLAS and no model: the router and the
# mapping wrapper touch no float math. The router object and the two shared UI
# copybooks are prerequisites, so a router or copybook edit recompiles the
# binary. Same temp-name-then-rename discipline as the other drivers, so a cobc
# failure leaves no stale or partial binary behind.
build/test-output-router: build/obj/output-router.o cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/platform.cob tests/cobol/test-output-router.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-output-router.cob build/obj/output-router.o cobol/platform.cob || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/output-router-harness: the thin probe the Output_Router property test
# (tests/python/test_router_props.py, Properties 6 and 7) drives on stdin (M8
# task 1.2). Links the router object module and the M2 platform wrapper (for
# PF-FLUSH, which pushes the buffered stdout bytes out) plus its own driver
# source (the main, via -x). No BLAS and no model: the router and the flush
# wrapper touch no float math, so the FFI audit sees only COBOL CALL targets.
# The router object and the two shared UI copybooks are prerequisites, so a
# router or copybook edit recompiles the binary. Same temp-name-then-rename
# discipline as the other drivers, so a cobc failure leaves no stale or partial
# binary behind.
build/output-router-harness: build/obj/output-router.o cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/platform.cob tests/cobol/output-router-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/output-router-harness.cob build/obj/output-router.o cobol/platform.cob || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/test-streamer: the M8 Streamer unit driver (task 2.1). Links the
# streamer object module and the M2 platform wrapper (the streamer CALLs
# PF-FLUSH, and the driver uses PF-MAP-FILE / PF-UNMAP-FILE to read back the
# bytes it captured to a temp file) plus its own driver source (the main, via
# -x). No BLAS and no model: the streamer and the platform wrapper touch no
# float math. The streamer object and the two shared UI copybooks are
# prerequisites, so a streamer or copybook edit recompiles the binary. Same
# temp-name-then-rename discipline as the other drivers, so a cobc failure
# leaves no stale or partial binary behind.
build/test-streamer: build/obj/streamer.o cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/platform.cob tests/cobol/test-streamer.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-streamer.cob build/obj/streamer.o cobol/platform.cob || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/streamer-harness: the thin probe the Streamer property test
# (tests/python/test_streamer_props.py, Properties 1-5) drives on stdin (M8
# task 2.4). Links the Streamer object, the Output_Router object (so the
# task 4.3 styled-run wiring has it available; the Streamer calls no router
# entry yet), and the M2 platform wrapper (for PF-FLUSH) plus its own driver
# source (the main, via -x). No BLAS and no model: the Streamer, router, and
# flush wrapper touch no float math, so the FFI audit sees only COBOL CALL
# targets. The two objects and the two shared UI copybooks are prerequisites,
# so a Streamer/router or copybook edit recompiles the binary. Same
# temp-name-then-rename discipline as the other drivers, so a cobc failure
# leaves no stale or partial binary behind.
build/streamer-harness: build/obj/streamer.o build/obj/output-router.o cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/platform.cob tests/cobol/streamer-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/streamer-harness.cob build/obj/streamer.o build/obj/output-router.o cobol/platform.cob || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/test-tui: the M8 TUI unit driver (task 3.1). Links the TUI object, the
# Output_Router object (the TUI's every write goes through OR-WRITE), the M2
# BLAS wrapper with -lopenblas (the TUI and the driver call BL-THREAD-COUNT for
# the Facts_Line), and the M2 platform wrapper (the driver uses PF-MAP-FILE /
# PF-UNMAP-FILE to read back the bytes it captured to a temp file) plus its own
# driver source (the main, via -x). The two objects and the three UI copybooks
# are prerequisites, so a TUI/router or copybook edit recompiles the binary.
# Same temp-name-then-rename discipline as the other drivers, so a cobc failure
# leaves no stale or partial binary behind.
build/test-tui: build/obj/tui.o build/obj/output-router.o cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/copy/banner.cpy cobol/blas.cob cobol/platform.cob tests/cobol/test-tui.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/test-tui.cob build/obj/tui.o build/obj/output-router.o cobol/blas.cob cobol/platform.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/tui-harness: the thin probe the TU-STATUS throughput property test
# (tests/python/test_status_props.py, Property 8) drives on stdin (M8 task
# 3.3). Links the TUI object, the Output_Router object (TU-STATUS writes its
# status lines through OR-WRITE), and the M2 platform wrapper (for PF-FLUSH)
# plus its own driver source (the main, via -x). No model (no weights or
# tokenizer) is loaded. BLAS is linked (cobol/blas.cob + -lopenblas) only to
# resolve the BL-THREAD-COUNT symbol that TU-BANNER leaves in build/obj/tui.o:
# TU-STATUS itself calls no library, but a static link (-fstatic-call) of the
# whole TUI object must resolve every symbol it references, exactly as
# build/test-tui does. The two objects and the three UI copybooks are
# prerequisites, so a TUI/router or copybook edit recompiles the binary. Same
# temp-name-then-rename discipline as the other harnesses, so a cobc failure
# leaves no stale or partial binary behind.
build/tui-harness: build/obj/tui.o build/obj/output-router.o cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/copy/banner.cpy cobol/blas.cob cobol/platform.cob tests/cobol/tui-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/tui-harness.cob build/obj/tui.o build/obj/output-router.o cobol/blas.cob cobol/platform.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# build/tui-layout-harness: the thin probe the M8b layout/throughput property
# test (tests/python/test_m8b_layout_props.py, Properties 1, 2, 3) drives on
# stdin (M8b task 2.2). Links the TUI object (TU-HEADER centers the Logo and
# emits the real CUP escapes), the Output_Router object (OR-CURSOR-POS /
# OR-SCROLL-REGION), and the M2 platform wrapper (PF-FLUSH) plus its own driver
# source (the main, via -x). No model (no weights or tokenizer) is loaded. BLAS
# is linked (cobol/blas.cob + -lopenblas) only to resolve the BL-THREAD-COUNT
# symbol that TU-BANNER leaves in build/obj/tui.o (a static -fstatic-call link
# must resolve every symbol the object references); this harness never calls it,
# exactly like build/test-tui and build/tui-harness. The two objects and the
# three UI copybooks are prerequisites, so a TUI/router or copybook edit
# recompiles the binary. Same temp-name-then-rename discipline as the other
# harnesses, so a cobc failure leaves no stale or partial binary behind.
build/tui-layout-harness: build/obj/tui.o build/obj/output-router.o cobol/copy/ui-state.cpy cobol/copy/ui-args.cpy cobol/copy/banner.cpy cobol/blas.cob cobol/platform.cob tests/cobol/tui-layout-harness.cob
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp tests/cobol/tui-layout-harness.cob build/obj/tui.o build/obj/output-router.o cobol/blas.cob cobol/platform.cob $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
	@mv $@.tmp $@

# Run a single Python test through make with the venv env the Makefile
# already exports (PYTHONPATH, PYTHONPYCACHEPREFIX). COBOTRON_PBT comes from
# the environment, defaulting to fast, so every test goes through make.
.PHONY: t
t: ## Run one Python test in the venv env: make t T=tests/python/foo.py
	@test -n "$(T)" || { echo "t: set T=<path to a python test>"; exit 2; }
	@COBOTRON_PBT=$${COBOTRON_PBT:-fast} $(PY) $(T)
