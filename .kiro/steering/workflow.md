---
inclusion: always
---

# How I want to work

- One spec per roadmap milestone (`roadmap.md` in steering). A new spec starts only after the previous milestone's gate passes.
- Every task ends with a command I can run and a line it must print. Run it, show me the last lines and the exit code, then mark the task done. A clean compile is not a passing gate.
- Always run tests through `make`, never by calling `python`, `env` or `.venv/bin/python` directly: use `make t T=<path>` for a single Python test (COBOTRON_PBT defaults to fast) or a `make test-*` target. Every command I approve should be a `make` command, so I can trust `make` alone.
- Correctness is numeric. When COBOL output disagrees with the transformers/numpy reference, the reference is right until proven otherwise. Never change a fixture or a tolerance to make a test pass; fix the code or explain, with evidence, why the reference is wrong.
- When several stages fail, fix the earliest one first. Later stages inherit errors.
- Keep COBOL doing the model work. If something is slow in COBOL, find a better COBOL algorithm or table; do not move it to another language.
- I do not know COBOL. When you use a COBOL feature that is not obvious (reserved words, storage classes, how CALL passes arguments), say so in one sentence so I learn it.
- Commit at the end of each milestone with a conventional-commit message. Never commit `models/`, `build/`, `.venv/`.

## Keeping it fast

M1 took most of a day, mostly re-running slow checks. From M2 on:
- After a task, run only that task's own test. Full model runs, conversions, sha256 of big files and full property runs only at checkpoint tasks and the final gate.
- Earlier milestones' suites (make test from M1 takes ~6 min) run only at the final gate, not at checkpoints, unless the task changed their files.
- Make targets have real dependencies, so nothing rebuilds or reconverts when inputs did not change. Recompile only the COBOL program that changed.
- Property tests have two profiles: fast (about 50 examples) per task, full at checkpoints and the gate.
- Tests that need the model use the smallest input that proves the point (one token, one layer) unless the task is about the whole model.
- A per-task test that takes more than a minute is a design problem. Say so and propose a smaller test.
- When running commands, show me only the last lines and the exit code, not full logs. Read big files with head/grep, not whole.
- Independent tasks (separate test drivers, generators) can run in parallel with subagents.
- Aim for 20 to 30 tasks per spec. Group small steps into one task.
- Ask me only when a requirement and reality disagree. Smaller choices: pick one, write it in the design, keep going.
- don't build COBOL in parallel. Two make runs at the same time break each other (happened in M3). COBOL tasks one by one, only Python tasks in parallel.