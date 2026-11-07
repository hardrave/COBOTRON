# COBOTRON build entry point. `make help` lists the targets.

PY        := .venv/bin/python
COBC      := cobc
# -I cobol/copy so COPY "<name>.cpy" finds the shared copybooks (the M3
# loader and its test drivers are the first COBOL sources to use COPY).
COBFLAGS  := -x -free -fstatic-call -I cobol/copy
BLAS_LIB  := -lopenblas
CONFIG    ?=
LINT_DIRS := tools tests/python
# `test` passes make to its script through SUBMAKE, not $(MAKE): GNU make runs
# any recipe line that names $(MAKE) even under `make -n`.
SUBMAKE   := $(MAKE)

export PYTHONPATH := $(CURDIR)
export PYTHONPYCACHEPREFIX := $(CURDIR)/build/pycache

.DEFAULT_GOAL := help

.PHONY: help bootstrap venv venv-check toolchain-check download check-config convert inspect-weights \
        inspect-tokenizer fixtures lint test test-fixtures-determinism \
        test-m1 test-m2 test-blas test-platform test-ffi-audit \
        test-m3 test-weight-loader test-query-projection \
        test-m4 test-tokenizer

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

test: ## Run test-m1, test-m2, test-m3, test-m4; final line M4 TESTS: all passed
	@st=0; \
	"$(SUBMAKE)" --no-print-directory test-m1 || st=1; \
	"$(SUBMAKE)" --no-print-directory test-m2 || st=1; \
	"$(SUBMAKE)" --no-print-directory test-m3 || st=1; \
	"$(SUBMAKE)" --no-print-directory test-m4 || st=1; \
	exit $$st

test-fixtures-determinism: ## Run make fixtures twice in place; acceptance.json hashes must be equal
	@bash tests/integration/fixtures-determinism.sh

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

# Run a single Python test through make with the venv env the Makefile
# already exports (PYTHONPATH, PYTHONPYCACHEPREFIX). COBOTRON_PBT comes from
# the environment, defaulting to fast, so every test goes through make.
.PHONY: t
t: ## Run one Python test in the venv env: make t T=tests/python/foo.py
	@test -n "$(T)" || { echo "t: set T=<path to a python test>"; exit 2; }
	@COBOTRON_PBT=$${COBOTRON_PBT:-fast} $(PY) $(T)
