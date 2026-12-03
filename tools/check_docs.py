"""The M10 documentation guard (module `tools.check_docs`).

`make check-docs` runs this module: a fast, offline, pure-text check of
`README.md` against `docs/benchmarks.md`. It never loads the model, runs the
runtime, or touches the network (R6.6); it is well under a second of text work
(R6.7). Two checks:

  * every Repository_Relative_Link in the README (a Markdown `[text](target)`
    whose target is a path inside the repository, not an external URL and not
    the Video_Placeholder) resolves, with its `#fragment` stripped, to a file
    that exists (R6.3);
  * every Tok_Per_Second_Number in the README (a numeric token immediately
    before `tok/s`) appears verbatim as a substring of `docs/benchmarks.md`
    (R6.4).

Task 1.1 added the four pure helpers below and the Video_Placeholder marker
constant; task 1.2 adds the `main()` entry point, its diagnostics, and the
exit-code contract. Every helper here is side-effect-free over its arguments
(`unresolved_links` only *reads* the filesystem, through `Path.exists`), so the
property driver `tests/python/test_check_docs.py` can drive them directly.
"""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

from tools.checkpoint import REPO_ROOT

# The Video_Placeholder marker (R5.2): a comment-style marker carrying no live
# URL, into which the author later pastes the demo video link. `check-docs`
# excludes any link whose target is this marker from the repository-relative
# link check (R6.5), so the placeholder is never reported as a broken link.
VIDEO_PLACEHOLDER = "<!-- DEMO_VIDEO_URL -->"

# A Markdown inline link: `[text](target)`. The text may be empty; the target
# runs up to the closing paren. A trailing `"title"` (Markdown's optional link
# title) is dropped by taking the first whitespace-delimited token of the target.
_LINK = re.compile(r"\[([^\]]*)\]\(([^)]+)\)")

# External link schemes the repository-relative check ignores (R6.5). Matched
# case-insensitively against the start of the target.
_EXTERNAL_SCHEMES = ("http:", "https:", "mailto:")

# A Tok_Per_Second_Number: a bare base-ten number (optionally fractional)
# immediately preceding `tok/s`, captured as the verbatim string that appeared
# (R6.4). Any run of whitespace is allowed between the number and `tok/s`.
_TOK_S_NUMBER = re.compile(r"([0-9]+(?:\.[0-9]+)?)\s*tok/s")


@dataclass(frozen=True)
class Link:
    """One Markdown inline link kept for the repository-relative check.

    `text` is the display text, `target` is the raw `(target)` as written
    (including any `#fragment`), and `path` is the fragment-stripped repository-
    relative path that resolution tests against `repo_root`.
    """

    text: str
    target: str
    path: str


def extract_repo_links(markdown: str, placeholder_marker: str) -> list[Link]:
    """The Repository_Relative_Links in `markdown`, in order of appearance.

    Keeps only Markdown `[text](target)` links whose target is a path inside the
    repository: an external scheme (`http:`, `https:`, `mailto:`), a pure anchor
    (`#...`), or the Video_Placeholder marker is dropped (R6.5). The target's
    optional Markdown title is removed and its `#fragment` is stripped before
    resolution, so a link like `[docs](docs/x.md#heading)` resolves against
    `docs/x.md` (R6.3). A link whose target is empty once the fragment is
    stripped is dropped too.
    """
    links: list[Link] = []
    for match in _LINK.finditer(markdown):
        text = match.group(1)
        raw_target = match.group(2).strip()
        if not raw_target:
            continue
        # The Video_Placeholder marker contains spaces, so it is matched against
        # the whole raw target before any title-stripping (R6.5).
        if raw_target == placeholder_marker:
            continue
        # Drop any optional Markdown link title: `(path "a title")`.
        target = raw_target.split()[0]
        lowered = target.lower()
        if lowered.startswith(_EXTERNAL_SCHEMES):
            continue
        if target.startswith("#"):
            continue
        if target == placeholder_marker:
            continue
        path = target.split("#", 1)[0]
        if not path:
            continue
        links.append(Link(text=text, target=target, path=path))
    return links


def unresolved_links(links: list[Link], repo_root: Path) -> list[Link]:
    """The `links` whose fragment-stripped target does not exist under `repo_root`.

    A link resolves when `repo_root / link.path` names an existing file or
    directory; the rest are returned in order so the caller can report each one
    with its referenced path (R6.3). The only side effect is reading the
    filesystem through `Path.exists`.
    """
    return [link for link in links if not (repo_root / link.path).exists()]


def extract_tok_s_numbers(markdown: str) -> list[str]:
    """Every numeric token immediately preceding `tok/s`, verbatim, in order (R6.4)."""
    return [match.group(1) for match in _TOK_S_NUMBER.finditer(markdown)]


def unmatched_numbers(numbers: list[str], benchmarks_text: str) -> list[str]:
    """The tok/s `numbers` whose exact string is not a substring of `benchmarks_text`.

    A number is backed only when its verbatim string appears in the benchmarks
    document; the unbacked numbers are returned in order so each can be reported
    (R6.4). No rounding or re-formatting: the comparison is an exact substring
    test of the string as it appeared in the README.
    """
    return [number for number in numbers if number not in benchmarks_text]


# --- Task 1.2: the main() entry point, diagnostics, and exit-code contract ---
#
# `make check-docs` runs `python -m tools.check_docs`, which calls `main()`. It
# reads `README.md` and `docs/benchmarks.md` (anchored at the repository root,
# the same REPO_ROOT idiom tools.bench uses), runs the two pure checks above,
# and maps the findings to an exit code: 0 and a single success line when the
# README has no unresolved repository-relative link and no unbacked tok/s number
# (R6.2), non-zero otherwise, having printed each unresolved link with its
# referenced path (R6.3) and each unmatched number (R6.4). A file that cannot be
# read names the unreadable file and exits non-zero (R6.8). No model, runtime,
# or network is touched (R6.6), and the work is pure text, well under 10 s (R6.7).

# The single line a clean run prints to standard output; the gate matches it.
SUCCESS_LINE = "check-docs: ok"

# The non-zero exit code any failure returns (a read failure, an unresolved
# link, or an unbacked tok/s number). Fail-closed, like tools.bench.
FAILURE_EXIT_CODE = 1

# The default documents, anchored at the repository root. argv may override them
# (so a test can drive a temporary README/benchmarks pair); links are resolved
# against the README's own directory, which for the default is REPO_ROOT.
DEFAULT_README = REPO_ROOT / "README.md"
DEFAULT_BENCHMARKS = REPO_ROOT / "docs" / "benchmarks.md"


def _read_text(path: Path) -> str | None:
    """Read `path` as UTF-8, or return `None` after naming the unreadable file (R6.8)."""
    try:
        return path.read_text(encoding="utf-8")
    except OSError as exc:
        print(f"check-docs: cannot read {path}: {exc}", flush=True)
        return None


def main(argv: list[str] | None = None) -> int:
    """Check `README.md` against `docs/benchmarks.md`; return the exit code (R6.2).

    Reads both documents (a read failure names the file and returns non-zero,
    R6.8), then runs the two pure checks: every Repository_Relative_Link resolves
    (R6.3) and every Tok_Per_Second_Number is backed by the benchmark report
    (R6.4). On a clean result prints the single `check-docs: ok` line and returns
    0; otherwise prints each unresolved link with its referenced path and each
    unbacked number, then returns the Failure_Exit_Code. All output is on
    standard output so one capture sees both the success line and the
    diagnostics. Pure text work -- no model, runtime, or network (R6.6, R6.7).
    """
    if argv is None:
        argv = sys.argv[1:]
    parser = argparse.ArgumentParser(
        prog="tools.check_docs",
        description=(
            "M10 documentation guard: every repository-relative README link "
            "resolves and every tok/s number is backed by docs/benchmarks.md."
        ),
    )
    parser.add_argument(
        "--readme",
        default=str(DEFAULT_README),
        help="path to the README to check (default: the repository README.md)",
    )
    parser.add_argument(
        "--benchmarks",
        default=str(DEFAULT_BENCHMARKS),
        help="path to the benchmark report backing the tok/s numbers (default: docs/benchmarks.md)",
    )
    args = parser.parse_args(argv)

    readme_path = Path(args.readme)
    benchmarks_path = Path(args.benchmarks)

    readme_text = _read_text(readme_path)
    if readme_text is None:
        return FAILURE_EXIT_CODE
    benchmarks_text = _read_text(benchmarks_path)
    if benchmarks_text is None:
        return FAILURE_EXIT_CODE

    # Repository-relative links resolve against the README's own directory, which
    # for the default README is the repository root.
    repo_root = readme_path.resolve().parent

    links = extract_repo_links(readme_text, VIDEO_PLACEHOLDER)
    missing = unresolved_links(links, repo_root)
    numbers = extract_tok_s_numbers(readme_text)
    unmatched = unmatched_numbers(numbers, benchmarks_text)

    if not missing and not unmatched:
        print(SUCCESS_LINE, flush=True)
        return 0

    for link in missing:
        print(
            f"check-docs: unresolved repository-relative link [{link.text}]"
            f"({link.target}) -> {link.path}",
            flush=True,
        )
    for number in unmatched:
        print(
            f"check-docs: tok/s number not backed by {benchmarks_path}: {number}",
            flush=True,
        )
    return FAILURE_EXIT_CODE


if __name__ == "__main__":
    raise SystemExit(main())
