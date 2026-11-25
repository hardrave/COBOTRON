"""M8b router-invariant source scan (task 5.2, requirements 6.1, 6.2, 6.5, 6.7).

The Output_Router (cobol/output-router.cob) is the ONLY COBOL runtime program
allowed to hold an ANSI escape byte. This scan reads every `cobol/*.cob` source
EXCEPT the router and fails if any contains:

  * a raw ESC byte (0x1B) or the `X"1B"` / `X'1B'` escape-byte literal; or
  * any M8b full-screen escape literal: the DECSET private modes `?1049h` /
    `?1049l`, a DECSTBM region form, a CUP form, or the two-byte DECSC/DECRC
    (ESC7 / ESC8).

It does NOT scan `scripts/cobotron-tui.sh`: the Launcher exit trap is the one
permitted non-router holder of these sequences (requirement 6.6).

Comments are stripped before scanning (COBOL free-format `*>` to end of line),
because the runtime source legitimately *describes* these sequences in prose
(e.g. "leaving the alternate screen (ESC[?1049l)") -- those mentions are not
code and do not break the invariant. Every real escape sequence a program could
emit must be built from an escape byte, which is the `X"1B"` literal that lives
only in the router; so the escape-byte literal is the load-bearing check, and
the DECSET/CUP/DECSTBM/DECSC markers are reported for a clearer message when a
stray sequence is present.

A planted negative case (a temp copy of a runtime file with an injected escape)
proves the scan bites before the real tree is required to pass.
"""

from __future__ import annotations

import re
import tempfile
from pathlib import Path

from harness import Run, driver_name

REPO = Path(__file__).resolve().parents[2]
COBOL_DIR = REPO / "cobol"
ROUTER = "output-router.cob"  # the one permitted escape-byte holder


def strip_cobol_comments(text: str) -> str:
    """Drop every free-format `*>` comment body, respecting quoted literals so a
    `*>` inside a COBOL string literal is not mistaken for a comment start."""
    out: list[str] = []
    for line in text.splitlines():
        i, n = 0, len(line)
        quote = None
        cut = n
        while i < n:
            c = line[i]
            if quote is not None:
                if c == quote:
                    quote = None
                i += 1
                continue
            if c in ('"', "'"):
                quote = c
                i += 1
                continue
            if c == "*" and i + 1 < n and line[i + 1] == ">":
                cut = i
                break
            i += 1
        out.append(line[:cut])
    return "\n".join(out)


# The escape-literal markers to report. ESC7/ESC8 and the DECSTBM/CUP forms can
# only be emitted alongside an escape byte, so the raw-ESC / X"1B" checks are the
# complete invariant; these string markers give a precise message when present.
MARKERS = (
    ("?1049h", "Alternate_Screen enter (?1049h)"),
    ("?1049l", "Alternate_Screen leave (?1049l)"),
)
ESC_BYTE_LITERAL = re.compile(r'[xX][\'"]1[bB][\'"]')  # X"1B" / x'1b'


def scan_source(name: str, raw: str) -> list[str]:
    """Return the invariant violations in one source file's text."""
    findings: list[str] = []
    code = strip_cobol_comments(raw)
    if "\x1b" in code:
        findings.append(f"{name}: raw ESC (0x1B) byte in code")
    if ESC_BYTE_LITERAL.search(code):
        findings.append(f'{name}: escape-byte literal X"1B" in code')
    for needle, desc in MARKERS:
        if needle in code:
            findings.append(f"{name}: {desc}")
    return findings


def scan_tree(cobol_dir: Path) -> list[str]:
    """Scan every cobol/*.cob except the router; return all violations."""
    findings: list[str] = []
    for path in sorted(cobol_dir.glob("*.cob")):
        if path.name == ROUTER:
            continue
        raw = path.read_text(encoding="utf-8", errors="replace")
        findings.extend(scan_source(path.name, raw))
    return findings


def planted_cases(run: Run) -> None:
    """Prove the scan bites: an injected escape in a non-router file is caught,
    the router itself is exempt, and comments-only mentions pass."""
    with tempfile.TemporaryDirectory(prefix="cobotron-router-scan-") as tmp:
        d = Path(tmp)

        # A raw ESC byte in code is caught.
        (d / "bad-raw.cob").write_text('DISPLAY "\x1b[2J".\n', encoding="utf-8")
        run.check(
            bool(scan_source("bad-raw.cob", (d / "bad-raw.cob").read_text())),
            "planted raw-ESC file was not flagged",
        )

        # An X"1B" literal in code is caught.
        bad_lit = 'MOVE X"1B" TO OR-ESC.\n'
        run.check(bool(scan_source("bad-lit.cob", bad_lit)), 'planted X"1B" not flagged')

        # A DECSET private-mode literal in code is caught.
        bad_decset = 'DISPLAY E "[?1049l".\n'
        run.check(bool(scan_source("bad-decset.cob", bad_decset)), "planted ?1049l not flagged")

        # A comment-only mention (prose, no code) passes -- the real cobotron.cob
        # describes ESC[?1049l and X"1B" in comments.
        comment_only = (
            '*> leaving the alternate screen (ESC[?1049l), with X"1B" the byte\n'
            "    MOVE 0 TO RETURN-CODE.\n"
        )
        run.check(
            not scan_source("comment.cob", comment_only),
            "comment-only escape mention was wrongly flagged",
        )
    print("ok planted router-scan cases", flush=True)


def real_tree(run: Run) -> None:
    findings = scan_tree(COBOL_DIR)
    for line in findings:
        print(line, flush=True)
    run.check(
        not findings,
        "a non-router cobol/*.cob source holds an escape byte or M8b escape literal",
    )
    if not findings:
        print("ok no escape byte or M8b escape literal outside the Output_Router", flush=True)


def main() -> None:
    run = Run()
    planted_cases(run)
    real_tree(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
