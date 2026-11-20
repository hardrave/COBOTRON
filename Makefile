# COBOTRON build entry point. `make help` lists the targets.

PY        := .venv/bin/python
COBC      := cobc
# -I cobol/copy so COPY "<name>.cpy" finds the shared copybooks (the M3
# loader and its test drivers are the first COBOL sources to use COPY).
COBFLAGS  := -x -free -fstatic-call -I cobol/copy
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

.PHONY: help bootstrap venv venv-check toolchain-check download check-config convert inspect-weights \
        inspect-tokenizer fixtures lint test test-fixtures-determinism bench bench-genc \
        test-m1 test-m2 test-blas test-platform test-ffi-audit \
        test-m3 test-weight-loader test-query-projection \
        test-m4 test-tokenizer \
        test-m5 test-rmsnorm test-rope test-attention test-ffn test-header-scalars \
        test-sampler test-chat-sys test-m6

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
# binary. Same temp-name-then-rename discipline as the M2/M3/M4 binaries:
# compile to $@.tmp, rename only on success, drop any stale binary first, so a
# cobc failure leaves no stale or partial binary behind.
build/cobotron: cobol/cobotron.cob $(FW_OBJECTS) $(FW_COPY) build/obj/sampler.o cobol/copy/sampler.cpy $(WL_SOURCES) $(WL_COPYBOOKS) $(COBOTRON_TOK) $(TOK_COPY)
	@mkdir -p $(@D)
	@rm -f $@
	$(COBC) $(COBFLAGS) -o $@.tmp cobol/cobotron.cob $(FW_OBJECTS) build/obj/sampler.o $(WL_SOURCES) $(COBOTRON_TOK) $(BLAS_LIB) || { rm -f $@.tmp; exit 1; }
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

# Run a single Python test through make with the venv env the Makefile
# already exports (PYTHONPATH, PYTHONPYCACHEPREFIX). COBOTRON_PBT comes from
# the environment, defaulting to fast, so every test goes through make.
.PHONY: t
t: ## Run one Python test in the venv env: make t T=tests/python/foo.py
	@test -n "$(T)" || { echo "t: set T=<path to a python test>"; exit 2; }
	@COBOTRON_PBT=$${COBOTRON_PBT:-fast} $(PY) $(T)
