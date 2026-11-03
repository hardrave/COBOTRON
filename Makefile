# COBOTRON build entry point. `make help` lists the targets.

PY        := .venv/bin/python
COBC      := cobc
COBFLAGS  := -x -free -fstatic-call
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
        test-m1 test-m2 test-blas test-platform test-ffi-audit

# The M2 property drivers that test-m2 runs alongside the M2_Test_Suite.
M2_PROPERTY_DRIVERS := test_blas_gemv test_blas_gemm test_blas_threads \
                       test_wrapper_contract test_platform_map test_platform_clock \
                       test_ffi_audit_classify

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

test: ## Run test-m1 then test-m2; final line M2 TESTS: all passed
	@st=0; \
	"$(SUBMAKE)" --no-print-directory test-m1 || st=1; \
	"$(SUBMAKE)" --no-print-directory test-m2 || st=1; \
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
