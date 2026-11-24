"""The FFI_Audit (Requirement 12): no C source, wrappers the only FFI bridge.

A stdlib-only driver, same shape as the M1 Python drivers. It enumerates the
repository's git-tracked files, flags any C source (`.c`/`.h`), and scans every
tracked COBOL file for CALL statements:

- a CALL to a Library_Symbol (a quoted literal with at least one letter and no
  uppercase letter, e.g. `sgemv_`, `mmap`) outside the two wrappers is a stray
  call and fails the audit;
- inside a wrapper, a library CALL must be in that wrapper's allowlist;
- a Dynamic_Call (`CALL identifier`, a bare data name) outside the two wrappers
  fails;
- `SYSTEM` and any literal with an uppercase letter (a COBOL program-id) are
  permitted.

COBOL lets the `CALL` verb and its target literal sit on different source lines,
so the file is tokenized into a flat token stream (comments and string bodies
handled) rather than scanned line by line; the target is the token after the
`CALL` verb, and the reported line is the 1-based line of the `CALL` verb.

Audit_Exceptions: three COBOL files predate or sit outside the wrappers and
deliberately call libraries directly, so they are exempt from the CALL scan (but
not from the no-C-source rule):
- `spikes/spike-ffi.cob` is the throwaway FFI probe (see `spikes/NOTES.md`);
- `spikes/tty-signal.cob` is a throwaway libcob signal probe (see
  `spikes/NOTES.md`): it calls fflush/pause directly to observe whether libcob
  restores the terminal on a signal, so it is not engine code;
- `tests/cobol/test-toolchain.cob` is the M1 toolchain smoke test, whose own
  comment calls itself the one exception to "all OpenBLAS calls live in
  cobol/blas.cob", made before that wrapper existed.
Every other COBOL file, the two wrappers included, is audited in full.

`main()` runs planted cases on temporary git repositories (a `.h` entry, a stray
lowercase call, a cross-line CALL, a non-allowlisted call in a synthetic
wrapper, a Dynamic_Call, a simulated `git ls-files` failure, and clean repos),
then audits this real repository, and prints `FFI-AUDIT TESTS: all passed`
only when every check passed.
"""

from __future__ import annotations

import subprocess
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

from harness import Run, driver_name

REPO_ROOT = Path(__file__).resolve().parents[2]

# The two wrappers: the only COBOL files allowed to call a library symbol.
BLAS_WRAPPER = "cobol/blas.cob"
PLATFORM_WRAPPER = "cobol/platform.cob"
WRAPPERS = (BLAS_WRAPPER, PLATFORM_WRAPPER)

# Each wrapper's Wrapper_Allowlist: the library symbols it may call.
ALLOWLISTS: dict[str, frozenset[str]] = {
    BLAS_WRAPPER: frozenset({"sgemv_", "sgemm_", "openblas_get_num_threads"}),
    PLATFORM_WRAPPER: frozenset(
        {
            "open",
            "close",
            "fstat",
            "mmap",
            "munmap",
            "clock_gettime",
            "fflush",
            "isatty",
            "ioctl",
            "tcflush",
        }
    ),
}

# COBOL files that deliberately bridge to C/Fortran and predate the wrappers;
# exempt from the CALL scan only (the no-C-source rule still applies to them).
# spikes/tty-signal.cob is a throwaway libcob signal probe (not engine code,
# like spikes/spike-ffi.cob): it calls fflush/pause directly to observe whether
# libcob restores the terminal on a signal (findings in spikes/NOTES.md).
AUDIT_EXCEPTIONS = frozenset(
    {
        "spikes/spike-ffi.cob",
        "spikes/tty-signal.cob",
        "tests/cobol/test-toolchain.cob",
    }
)

C_SOURCE_SUFFIXES = (".c", ".h")
COBOL_SUFFIXES = (".cob", ".cpy")


class LsFilesError(RuntimeError):
    """`git ls-files` could not enumerate the tracked files."""


# --- pure classification helpers (shared with the classify property test) ---


def is_c_source(path: str) -> bool:
    """True iff the path names a C source file, matching the suffix case-insensitively."""
    return path.lower().endswith(C_SOURCE_SUFFIXES)


def is_cobol_source(path: str) -> bool:
    """True iff the path names a COBOL source file (`.cob` or `.cpy`), case-insensitive."""
    return path.lower().endswith(COBOL_SUFFIXES)


def classify_call_target(kind: str, text: str) -> str:
    """Classify a CALL target token.

    `kind` is "literal" (a quoted literal; `text` is its content) or
    "identifier" (a bare data name). Returns:
      - "library": a quoted literal with at least one letter and no uppercase
        letter (a Library_Symbol such as `sgemv_` or `mmap`);
      - "program-id": any other quoted literal (uppercase letter present, as in
        `SYSTEM` or `BL-GEMV`, or a letterless literal) — a permitted COBOL
        program-id;
      - "dynamic": a bare identifier target — a Dynamic_Call.
    """
    if kind == "identifier":
        return "dynamic"
    has_letter = any(c.isalpha() for c in text)
    has_upper = any(c.isupper() for c in text)
    if has_letter and not has_upper:
        return "library"
    return "program-id"


# --- tokenizer ------------------------------------------------------------


@dataclass(frozen=True)
class Token:
    line: int  # 1-based line of the token's first character
    kind: str  # "word", "literal", "period" or "other"
    text: str  # a word's text, or a literal's content (quotes stripped)


def tokenize(text: str) -> list[Token]:
    """Tokenize free-format COBOL, dropping `*>` comments and reading literal bodies.

    Tracks a 1-based line number across the whole stream so a CALL verb and a
    target on a later line are still adjacent tokens.
    """
    tokens: list[Token] = []
    i, n, line = 0, len(text), 1
    while i < n:
        c = text[i]
        if c == "\n":
            line += 1
            i += 1
            continue
        if c in " \t\r":
            i += 1
            continue
        if c == "*" and i + 1 < n and text[i + 1] == ">":
            # `*>` inline comment: skip to end of line.
            while i < n and text[i] != "\n":
                i += 1
            continue
        if c in ('"', "'"):
            quote = c
            start = line
            i += 1
            buf: list[str] = []
            while i < n:
                ch = text[i]
                if ch == "\n":
                    line += 1
                    i += 1
                    continue
                if ch == quote:
                    if i + 1 < n and text[i + 1] == quote:  # "" is an escaped quote
                        buf.append(quote)
                        i += 2
                        continue
                    i += 1
                    break
                buf.append(ch)
                i += 1
            tokens.append(Token(start, "literal", "".join(buf)))
            continue
        if c.isalnum() or c in "-_":
            j = i
            while j < n and (text[j].isalnum() or text[j] in "-_"):
                j += 1
            tokens.append(Token(line, "word", text[i:j]))
            i = j
            continue
        if c == ".":
            tokens.append(Token(line, "period", "."))
            i += 1
            continue
        tokens.append(Token(line, "other", c))
        i += 1
    return tokens


@dataclass(frozen=True)
class Call:
    line: int  # 1-based line of the CALL verb
    kind: str  # "literal" or "identifier"
    name: str  # literal content, or the identifier text


def find_calls(text: str) -> list[Call]:
    """Every CALL verb in `text` with its target token (joined across lines)."""
    tokens = tokenize(text)
    calls: list[Call] = []
    for idx, tok in enumerate(tokens):
        if tok.kind != "word" or tok.text.upper() != "CALL":
            continue
        if idx + 1 >= len(tokens):
            continue
        target = tokens[idx + 1]
        if target.kind == "literal":
            calls.append(Call(tok.line, "literal", target.text))
        elif target.kind == "word":
            calls.append(Call(tok.line, "identifier", target.text))
        # A CALL with no literal/identifier target (period, etc.) is ignored.
    return calls


# --- the audit ------------------------------------------------------------


@dataclass
class Report:
    ok: bool = True
    lines: list[str] = field(default_factory=list)

    def fail(self, message: str) -> None:
        self.ok = False
        self.lines.append(message)


def git_ls_files(repo_root: Path) -> list[str]:
    """Tracked paths relative to `repo_root`, via `git ls-files -z`."""
    proc = subprocess.run(
        ["git", "ls-files", "-z"],
        cwd=repo_root,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise LsFilesError(proc.stderr.strip() or f"git ls-files exited {proc.returncode}")
    return [p for p in proc.stdout.split("\0") if p]


def run_audit(repo_root: Path, ls_files=git_ls_files) -> Report:
    """Audit the tracked files under `repo_root`; `ls_files` is injectable for tests."""
    report = Report()
    try:
        files = ls_files(repo_root)
    except LsFilesError as exc:
        report.fail(f"could not obtain the git-tracked file list: {exc}")
        return report

    for path in files:
        if is_c_source(path):
            report.fail(f"C source present: {path}")

    for path in files:
        if not is_cobol_source(path) or path in AUDIT_EXCEPTIONS:
            continue
        try:
            text = (repo_root / path).read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue  # tracked but not present in the working tree
        in_wrapper = path in WRAPPERS
        for call in find_calls(text):
            cls = classify_call_target(call.kind, call.name)
            if cls == "library":
                where = f"{path}:{call.line}: {call.name}"
                if in_wrapper:
                    if call.name not in ALLOWLISTS[path]:
                        report.fail(f"non-allowlisted library call: {where}")
                else:
                    report.fail(f"stray library call: {where}")
            elif cls == "dynamic" and not in_wrapper:
                report.fail(f"dynamic CALL outside the wrappers: {path}:{call.line}")

    return report


# --- planted cases --------------------------------------------------------


def make_git_repo(root: Path, files: dict[str, str]) -> None:
    """Create a throwaway git repo at `root` with `files` written and staged."""
    subprocess.run(["git", "init", "-q"], cwd=root, check=True, capture_output=True)
    for rel, content in files.items():
        path = root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    subprocess.run(["git", "add", "-A"], cwd=root, check=True, capture_output=True)


def program(program_id: str, body: str) -> str:
    """A minimal scannable COBOL program with `body` in its PROCEDURE DIVISION."""
    return (
        "IDENTIFICATION DIVISION.\n"
        f"PROGRAM-ID. {program_id}.\n"
        "PROCEDURE DIVISION.\n"
        "MAIN-ENTRY.\n"
        f"{body}"
        "    GOBACK.\n"
    )


# A clean wrapper pair and a caller, used by the "clean" planted repos.
CLEAN_FILES = {
    "README.md": "# not COBOL\n",
    "tools/helper.py": 'print("sgemv_")  # a literal in Python, not a COBOL CALL\n',
    "cobol/copy/blas.cpy": "01 BL-N BINARY-LONG.\n",  # a copybook: no CALLs
    "cobol/blas.cob": program(
        "BLAS",
        '    CALL "sgemv_" USING X END-CALL\n'
        '    CALL "sgemm_" USING X END-CALL\n'
        '    CALL "openblas_get_num_threads" RETURNING N END-CALL\n',
    ),
    "cobol/platform.cob": program(
        "PLATFORM",
        '    CALL "open" USING P RETURNING FD END-CALL\n'
        '    CALL "mmap" USING A RETURNING PTR END-CALL\n'
        '    CALL "SYSTEM" USING "stty sane" RETURNING RC END-CALL\n',
    ),
    "tests/cobol/test-blas.cob": program(
        "TESTBLAS",
        '    CALL "BL-GEMV" USING W X Y N K END-CALL\n'
        '    CALL "SYSTEM" USING "truncate -s 1 f" RETURNING RC END-CALL\n',
    ),
}


def planted_cases(run: Run) -> None:
    with tempfile.TemporaryDirectory(prefix="cobotron-ffi-") as tmp:
        tmp_root = Path(tmp)

        def audit_repo(name: str, files: dict[str, str]) -> Report:
            root = tmp_root / name
            root.mkdir()
            make_git_repo(root, files)
            return run_audit(root)

        def expect_finding(name: str, report: Report, needles: list[str]) -> None:
            run.check(not report.ok, f"{name}: expected a finding, audit passed")
            text = "\n".join(report.lines)
            missing = [s for s in needles if s not in text]
            run.check(
                not missing,
                f"{name}: findings {report.lines!r} are missing {missing!r}",
            )

        # 1. A tracked C header is flagged by path (criteria 1, 2).
        report = audit_repo("c-header", {**CLEAN_FILES, "src/util.H": "int x;\n"})
        expect_finding("c-header", report, ["src/util.H"])

        # 2. A stray lowercase library call in a non-wrapper file (criteria 3, 4).
        stray = program("OTHER", '    CALL "sgemv_" USING X END-CALL\n')
        report = audit_repo("stray-call", {**CLEAN_FILES, "cobol/other.cob": stray})
        call_line = stray.splitlines().index('    CALL "sgemv_" USING X END-CALL') + 1
        expect_finding("stray-call", report, ["cobol/other.cob", f":{call_line}:", "sgemv_"])

        # 2b. The CALL verb and its target on different lines: the reported line is
        # the CALL verb's line, proving tokens are joined across source lines.
        split = program("SPLIT", '    CALL\n        "mmap"\n        USING X END-CALL\n')
        report = audit_repo("cross-line", {**CLEAN_FILES, "cobol/split.cob": split})
        verb_line = split.splitlines().index("    CALL") + 1
        expect_finding("cross-line", report, ["cobol/split.cob", f":{verb_line}:", "mmap"])

        # 3. A non-allowlisted lowercase call inside a synthetic wrapper (criterion 5);
        # the wrapper's allowlisted calls alongside it must NOT be flagged.
        bad_wrapper = program(
            "BLAS",
            '    CALL "sgemv_" USING X END-CALL\n    CALL "malloc" USING X END-CALL\n',
        )
        report = audit_repo("wrapper-allowlist", {**CLEAN_FILES, "cobol/blas.cob": bad_wrapper})
        expect_finding("wrapper-allowlist", report, ["cobol/blas.cob", "malloc"])
        run.check(
            not any("sgemv_" in line for line in report.lines),
            f"wrapper-allowlist: allowlisted sgemv_ was flagged: {report.lines!r}",
        )

        # 4. A Dynamic_Call (bare identifier) outside the wrappers (criterion 6).
        dynamic = program("DYN", "    CALL WS-TARGET USING X END-CALL\n")
        report = audit_repo("dynamic-call", {**CLEAN_FILES, "cobol/dyn.cob": dynamic})
        dyn_line = dynamic.splitlines().index("    CALL WS-TARGET USING X END-CALL") + 1
        expect_finding("dynamic-call", report, ["cobol/dyn.cob", f":{dyn_line}"])
        run.check(
            all("WS-TARGET" not in line or "cobol/dyn.cob" in line for line in report.lines),
            f"dynamic-call: unexpected findings {report.lines!r}",
        )

        # 5. A simulated git ls-files failure: a directory that is not a git repo.
        non_repo = tmp_root / "not-a-repo"
        non_repo.mkdir()
        report = run_audit(non_repo)
        run.check(not report.ok, "ls-files-failure: expected a failure on a non-repo directory")
        run.check(
            any("git-tracked file list" in line for line in report.lines),
            f"ls-files-failure: no tracked-file-list error in {report.lines!r}",
        )

        # 6a. A clean repo (wrappers call only allowlisted + SYSTEM; callers use
        # uppercase program-ids) passes with no findings.
        report = audit_repo("clean", CLEAN_FILES)
        run.check(report.ok and not report.lines, f"clean: unexpected findings {report.lines!r}")

        # 6b. The Audit_Exceptions are exempt from the CALL scan: a repo whose spike
        # and toolchain test call libraries directly still passes, while a real
        # stray call in a non-exception file is still caught.
        exc_files = {
            **CLEAN_FILES,
            "spikes/spike-ffi.cob": program("SPIKE", '    CALL "mmap" USING X END-CALL\n'),
            "tests/cobol/test-toolchain.cob": program(
                "TOOLCHAIN", '    CALL "sgemv_" USING X END-CALL\n'
            ),
        }
        report = audit_repo("exceptions", exc_files)
        run.check(
            report.ok and not report.lines, f"exceptions: unexpected findings {report.lines!r}"
        )

    print("ok planted FFI-audit cases", flush=True)


def real_repo(run: Run) -> None:
    """Audit this repository; print any finding and fail if the rule is violated."""
    report = run_audit(REPO_ROOT)
    for line in report.lines:
        print(line, flush=True)
    run.check(report.ok, "real repository failed the FFI audit (see lines above)")
    if report.ok:
        print("ok real repository passes the FFI audit", flush=True)


def main() -> None:
    run = Run()
    planted_cases(run)
    real_repo(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
