#!/usr/bin/env bash
# COBOTRON installer (M9 task 1.1).
#
# A pure orchestrator: it runs the four existing make steps in order
# (make bootstrap, make download, make convert, make build/cobotron),
# announcing each before it runs and stopping on the first failure. Every piece
# of real logic -- package install (scripts/bootstrap.sh), download with lock
# verification and token redaction (tools/download.py), the pre-convert
# missing-file stop and SHA-256 output (scripts/convert.sh), the COBOL build --
# already lives in a make target and is tested there. This script adds only the
# sequencing, the per-step announcements, and the stop-on-failure; it owns none
# of the steps' internals.
#
# It reads, prints, and passes no Hugging Face token: the Token_Mechanism stays
# entirely in tools/download.py, so HF_TOKEN and any .hf_token never pass through
# here (Requirements 3.2, 3.3).
#
# Exit status: 0 when every step succeeds; non-zero as soon as a step fails.
#
# set -u (not set -e): each step's status is checked explicitly below, so the
# stop-on-failure logic lives in one visible place and does not depend on errexit.
set -u

# install.sh lives at the repository root, so resolve its own directory and cd
# there -- it then works from any current directory.
ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT" || exit 1

# The make command, overridable for the stubbed smoke test (same ${MAKE:-make}
# idiom as scripts/convert.sh and scripts/run-tests.sh).
MAKE_CMD="${MAKE:-make}"

# Run one install step. Print a begin message naming the step to stdout, run its
# make target, and on a non-zero exit print a failure message to stderr and stop
# with a non-zero status, running no later step.
#   $1  name    label used in the begin/failed messages
#   $2  target  the make target to invoke
run_step() {
    local name=$1 target=$2
    echo "INSTALL: $name"
    if ! "$MAKE_CMD" "$target"; then
        echo "INSTALL: $name failed" >&2
        exit 1
    fi
}

# The four Install_Steps, strictly in order. The build step's name is
# build/cobotron so its begin and failure lines name the actual target, and the
# target is build/cobotron, never a bare make (a bare make prints help because
# the Makefile sets .DEFAULT_GOAL := help).
run_step bootstrap bootstrap
run_step download download
run_step convert convert
run_step build/cobotron build/cobotron

echo "INSTALL: done"
exit 0
