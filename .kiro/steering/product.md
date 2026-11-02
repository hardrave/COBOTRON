---
inclusion: always
---

# Product

COBOTRON is a local inference runtime for Llama 3.2 1B Instruct written in GnuCOBOL. You type a question in a terminal, a 1.2B-parameter model answers, and the math that produced the answer ran in COBOL. OpenBLAS handles the weight-matrix products; nothing else is delegated.

Target: one model (Llama 3.2 1B Instruct, float32 weights), one platform (x86-64 Linux, Ubuntu 24.04), a fixed 2048-token context, single-turn questions. No GPU, no server, no other models, no quantization.

The acceptance test for the whole project is a single prompt, "What is the capital of Poland?", answered greedily. The answer must be, token for token, what float32 Hugging Face transformers produces for the same chat-formatted prompt. The fixture for that lives in `tests/fixtures/acceptance.json` once M1 produces it.

What "done" means at the end of the roadmap: the acceptance prompt streams the right answer in a green-on-black terminal UI, the tokenizer matches the Hugging Face tokenizer on a set of fixtures, every stage of the first transformer layer matches a numpy reference within a written tolerance, corrupted model files are refused, and an installer sets the whole thing up on a fresh machine.
