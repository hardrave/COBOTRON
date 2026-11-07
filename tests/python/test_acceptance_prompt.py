"""Task 8.3 of M4, Requirement 13: the acceptance prompt gives the fixture ids.

Two assertions, in order:

- The checkpoint `tokenizer.json` hashes to the fixture's
  `checkpoint_sha256["tokenizer.json"]`. COBOL does no hashing; this Python
  check ties the loaded `tokenizer.bin` to the pinned source through the M1
  conversion, so the 42 acceptance ids can be trusted (R13.4).
- `build/tok-cli chat <tokenizer.bin> <in-question> <out-ids>` on the
  acceptance question (`"What is the capital of Poland?"`) writes, id for id
  and in order, the fixture's 42 `prompt_ids` (R13.1).

tok-cli's chat subcommand reads the raw question bytes, runs the COBOL
Chat_Template and encoder, and writes the prompt ids as little-endian int32
(see the tok-cli header and DO-CHAT). The Acceptance_Fixture
(`tests/fixtures/acceptance.json`) is authoritative and only read; the expected
ids are never adjusted to make the test pass.

**Validates: Requirements 13.1, 13.4**
"""

from __future__ import annotations

import hashlib
import json
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import Run

from tools.convert_tokenizer import DEFAULT_OUT, DEFAULT_SOURCE

REPO_ROOT = Path(__file__).resolve().parents[2]
CLI = REPO_ROOT / "build" / "tok-cli"
TOKENIZER = DEFAULT_OUT  # models/cobotron/tokenizer.bin
TOKENIZER_JSON = DEFAULT_SOURCE  # the checkpoint tokenizer.json
FIXTURE = REPO_ROOT / "tests" / "fixtures" / "acceptance.json"

# driver_name("test_acceptance_prompt.py") would give ACCEPTANCE-PROMPT; the
# Makefile's test-m4 and the gate expect this exact run label, so set it here.
RUN_LABEL = "TOKENIZER-ACCEPTANCE"


def ensure_cli() -> None:
    """Build build/tok-cli if missing (make's rule has real deps, so this is cheap)."""
    if not CLI.exists():
        subprocess.run(["make", "build/tok-cli"], cwd=REPO_ROOT, check=True)


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1 << 24):
            digest.update(chunk)
    return digest.hexdigest()


def chat_ids(question: bytes, tmpdir: Path) -> list[int]:
    """Drive `tok-cli chat`; return the prompt ids it wrote as little-endian int32."""
    in_path = tmpdir / "q.bin"
    out_path = tmpdir / "pids.bin"
    in_path.write_bytes(question)
    if out_path.exists():
        out_path.unlink()
    proc = subprocess.run(
        [str(CLI), "chat", str(TOKENIZER), str(in_path), str(out_path)],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        timeout=120,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"tok-cli chat exited {proc.returncode}: {proc.stdout}{proc.stderr}")
    data = out_path.read_bytes()
    if len(data) % 4 != 0:
        raise RuntimeError(f"tok-cli wrote {len(data)} bytes, not a whole number of int32 ids")
    return list(struct.unpack(f"<{len(data) // 4}i", data))


def check_checkpoint_hash(run: Run, fixture: dict) -> bool:
    """The checkpoint tokenizer.json must match the fixture's pinned SHA-256 (R13.4)."""
    expected = fixture["checkpoint_sha256"]["tokenizer.json"]
    actual = _sha256(TOKENIZER_JSON)
    return run.check(
        actual == expected,
        f"checkpoint tokenizer.json sha256 {actual} != fixture {expected}; "
        f"the loaded tokenizer.bin is not tied to the pinned source",
    )


def check_prompt_ids(run: Run, fixture: dict, tmpdir: Path) -> None:
    """tok-cli chat on the acceptance question must give the 42 fixture prompt ids (R13.1)."""
    expected = fixture["prompt_ids"]
    question = fixture["prompt"].encode("utf-8")
    try:
        got = chat_ids(question, tmpdir)
    except RuntimeError as exc:
        run.check(False, f"{exc} (question {fixture['prompt']!r})")
        return
    run.check(
        got == expected,
        f"COBOL chat ids != fixture prompt_ids\n"
        f"  question {fixture['prompt']!r}\n"
        f"  expected ({len(expected)}) {expected}\n"
        f"  cobol    ({len(got)}) {got}",
    )


def main() -> None:
    ensure_cli()
    run = Run()
    fixture = json.loads(FIXTURE.read_text(encoding="utf-8"))
    # The hash ties tokenizer.bin to the pinned source; only then trust the ids.
    if check_checkpoint_hash(run, fixture):
        with tempfile.TemporaryDirectory(prefix="tok-acceptance-", dir=REPO_ROOT / "build") as tmp:
            check_prompt_ids(run, fixture, Path(tmp))
    run.finish(RUN_LABEL)


if __name__ == "__main__":
    main()
