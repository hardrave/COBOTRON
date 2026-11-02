---
inclusion: always
---

# How I want to work

- One spec per roadmap milestone (`roadmap.md` in steering). A new spec starts only after the previous milestone's gate passes.
- Every task ends with a command I can run and a line it must print. Run it, show me the last lines and the exit code, then mark the task done. A clean compile is not a passing gate.
- Correctness is numeric. When COBOL output disagrees with the transformers/numpy reference, the reference is right until proven otherwise. Never change a fixture or a tolerance to make a test pass; fix the code or explain, with evidence, why the reference is wrong.
- When several stages fail, fix the earliest one first. Later stages inherit errors.
- Keep COBOL doing the model work. If something is slow in COBOL, find a better COBOL algorithm or table; do not move it to another language.
- I do not know COBOL. When you use a COBOL feature that is not obvious (reserved words, storage classes, how CALL passes arguments), say so in one sentence so I learn it.
- Commit at the end of each milestone with a conventional-commit message. Never commit `models/`, `build/`, `.venv/`.
