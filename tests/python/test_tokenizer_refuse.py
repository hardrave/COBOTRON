"""Property 7: the COBOL loader refuses any single-defect file (Requirement 14).

`tools/break_tokenizer.py` derives ten defect Tokenizer_Files under
`build/broken-tok/`, each differing from the committed valid file by exactly
one defect that violates one Validation_Check while leaving every earlier check
in the fixed order satisfiable. This driver confirms that COBOL's `TK-LOAD`
(through `build/tok-cli check`) refuses each one and names the same failing
check the Python Tokenizer_Reader named:

- Property 7 (task 4.2): for every one of the ten defect files, `tok-cli check`
  prints `FORMAT <check>` naming the first failing Validation_Check (for
  `truncated`, the first check whose required bytes fall past the mapped length,
  which is `header_size`) and exits non-zero, so COBOL names the same check the
  reader named and leaves the tokenizer not loaded (R14.4). Because each
  `tok-cli` invocation is its own process that `TK-UNLOAD`s before exit, a
  refused load leaves no loaded tokenizer behind.

After the checks the generated files are deleted from `build/broken-tok/` and
the committed `models/cobotron/tokenizer.bin` is asserted byte-unchanged
(R14.5): the generator only reads it, and nothing here writes to `models/`.

Validates: Requirements 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 3.1, 3.2, 3.3,
3.4, 14.2, 14.4.
"""

from __future__ import annotations

import hashlib
import subprocess
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools import break_tokenizer  # noqa: I001

REPO_ROOT = Path(__file__).resolve().parents[2]
TOK_CLI = REPO_ROOT / "build" / "tok-cli"
MODEL = REPO_ROOT / "models" / "cobotron" / "tokenizer.bin"
OUT_DIR = REPO_ROOT / "build" / "broken-tok"

# The ten defect targets and the check each file is intended to fail. For the
# nine header/section/table defects the target name is also the failing check;
# the `truncated` file fails at break_tokenizer.TRUNCATED_CHECK (`header_size`,
# the first check whose required bytes fall past the shortened file length).
_INTENDED: dict[str, str] = {name: name for name, _ in break_tokenizer.DEFECTS}
_INTENDED["truncated"] = break_tokenizer.TRUNCATED_CHECK
TARGETS: tuple[str, ...] = tuple(_INTENDED)


def _sha256(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _ensure_cli(run: Run) -> bool:
    """Build build/tok-cli (dispatched alone, so no concurrent COBOL build)."""
    proc = subprocess.run(
        ["make", "build/tok-cli"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    if not run.check(
        proc.returncode == 0, f"make build/tok-cli exited {proc.returncode}: {proc.stderr}"
    ):
        return False
    return run.check(TOK_CLI.is_file(), f"{TOK_CLI} missing after build")


def _out_file(target: str) -> Path:
    return OUT_DIR / (target + ".bin")


def _check(path: Path) -> tuple[int, str]:
    """Run `tok-cli check <path>`; return (exit code, stripped stdout)."""
    proc = subprocess.run(
        [str(TOK_CLI), "check", str(path)],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode, proc.stdout.strip()


def _generate(run: Run) -> bool:
    """Generate the ten defect files from the committed valid Tokenizer_File."""
    code = break_tokenizer.main([str(MODEL), str(OUT_DIR)])
    return run.check(code == 0, f"break_tokenizer exited {code}, expected 0")


def examples(run: Run) -> None:
    """All ten expected defect files are present."""
    expected = {t + ".bin" for t in TARGETS}
    run.check(len(expected) == 10, f"expected 10 distinct targets, got {len(expected)}")
    names = {p.name for p in OUT_DIR.glob("*.bin")}
    run.check(
        expected <= names,
        f"missing defect files: {sorted(expected - names)}",
    )


# --- Property 7: COBOL refuses each defect and names its check ------------
# Validates: Requirements 2.1-2.8, 3.1-3.4, 14.2, 14.4


def property_refuses_and_names_check(run: Run) -> None:
    @PBT
    @given(target=st.sampled_from(TARGETS))
    def prop(target: str) -> None:
        intended = _INTENDED[target]
        path = _out_file(target)
        assert path.is_file(), f"{target}: {path} missing"

        code, out = _check(path)
        assert code != 0, f"{target}: tok-cli check exited 0, expected refusal"
        assert out == f"FORMAT {intended}", (
            f"{target}: tok-cli printed {out!r}, expected {'FORMAT ' + intended!r}"
        )

    run.property(prop, "Property 7: the loader refuses any single-defect file and names the check")


def main() -> None:
    run = Run()
    if not run.check(MODEL.is_file(), f"committed Tokenizer_File {MODEL} missing"):
        run.finish(driver_name(__file__))

    before = _sha256(MODEL)

    if _ensure_cli(run) and _generate(run):
        examples(run)
        property_refuses_and_names_check(run)

    # R14.5: delete the generated defect files; the committed models/ file is
    # only ever read, so it must be byte-unchanged after the whole run.
    for target in TARGETS:
        _out_file(target).unlink(missing_ok=True)
    after = _sha256(MODEL)
    run.check(
        before == after,
        f"committed Tokenizer_File changed: {before} -> {after}",
    )

    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
