# COBOTRON build entry point. `make help` lists the targets.

PY        := .venv/bin/python
COBC      := cobc
COBFLAGS  := -x -free -fstatic-call
CONFIG    ?=
LINT_DIRS := tools tests/python
# `test` passes make to its script through SUBMAKE, not $(MAKE): GNU make runs
# any recipe line that names $(MAKE) even under `make -n`.
SUBMAKE   := $(MAKE)

export PYTHONPATH := $(CURDIR)
export PYTHONPYCACHEPREFIX := $(CURDIR)/build/pycache

.DEFAULT_GOAL := help

.PHONY: help bootstrap venv venv-check toolchain-check download check-config convert inspect-weights \
        inspect-tokenizer fixtures lint test test-fixtures-determinism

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

test: ## Run the M1 test suite in order; final line M1 TESTS: all passed
	@MAKE="$(SUBMAKE)" bash scripts/run-tests.sh

test-fixtures-determinism: ## Run make fixtures twice in place; acceptance.json hashes must be equal
	@bash tests/integration/fixtures-determinism.sh

build/test-toolchain: tests/cobol/test-toolchain.cob
	@mkdir -p $(@D)
	$(COBC) $(COBFLAGS) -o $@ $< -lopenblas
