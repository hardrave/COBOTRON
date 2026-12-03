"""Fast logic test for the M10 documentation guard pure helpers (task 1.1).

Exercises the side-effect-free helpers in `tools.check_docs` -- no model run, no
network, well under a second:

  * extract_repo_links keeps only repository-relative Markdown links, dropping
    external schemes, bare anchors and the Video_Placeholder marker, and strips
    any `#fragment` before resolution (R6.3, R6.5);
  * unresolved_links returns the kept links whose stripped target does not exist
    under the repository root (R6.3);
  * extract_tok_s_numbers pulls every numeric token immediately before `tok/s`
    verbatim (R6.4);
  * unmatched_numbers returns the tok/s numbers whose exact string is not a
    substring of the benchmarks text (R6.4).

Task 1.2 adds the `main` entry point: Property 8 (its exit code mirrors the
findings -- zero and one success line exactly when there is no unresolved link
and no unbacked number, non-zero otherwise, R6.2/R6.3/R6.4) and unit examples
driving `main` over temporary README/benchmarks pairs (a good pair, a broken
link, an unbacked number, and an unreadable path).

Properties 6, 7, and 8 are driven through `Run.property`; the unit examples
through `Run.check`. On success the last line is `CHECK-DOCS TESTS: all passed`
(exit 0); any failure names the case and exits non-zero.
"""

from __future__ import annotations

import contextlib
import io
import tempfile
from dataclasses import dataclass
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.check_docs import (
    SUCCESS_LINE,
    VIDEO_PLACEHOLDER,
    extract_repo_links,
    extract_tok_s_numbers,
    unmatched_numbers,
    unresolved_links,
)
from tools.check_docs import main as check_docs_main

# A filename component from a small alphabet, so a generated target never begins
# with an external scheme (`http`, `mailto`) or a `#`, and never collides with
# the placeholder marker.
_WORD = st.text(alphabet="abcdefghij", min_size=1, max_size=5)


@dataclass(frozen=True)
class LinkCase:
    """A set of named repository links, each flagged as existing-on-disk or not."""

    names: list[str]  # distinct repository-relative file names referenced
    existing: list[bool]  # per name: whether the file is created under repo_root
    fragment: list[bool]  # per name: whether the link carries a `#frag` suffix


@st.composite
def link_cases(draw: st.DrawFn) -> LinkCase:
    names = draw(st.lists(_WORD.map(lambda w: f"{w}.md"), max_size=6, unique=True))
    existing = [draw(st.booleans()) for _ in names]
    fragment = [draw(st.booleans()) for _ in names]
    return LinkCase(names=names, existing=existing, fragment=fragment)


# Feature: m10-docs-refresh, Property 6: check-docs passes exactly when every
# repository-relative link resolves
# **Validates: Requirements 6.3, 6.5**
def property_6_links_resolve(run: Run) -> None:
    @PBT
    @given(link_cases())
    def prop(case: LinkCase) -> None:
        with tempfile.TemporaryDirectory() as directory:
            repo_root = Path(directory)
            for name, exists in zip(case.names, case.existing, strict=True):
                if exists:
                    (repo_root / name).write_text("x", encoding="utf-8")

            lines = []
            for name, has_frag in zip(case.names, case.fragment, strict=True):
                target = f"{name}#section" if has_frag else name
                lines.append(f"- [{name}]({target})")
            # Always include an external link, a bare anchor, and the placeholder,
            # none of which is a repository-relative link.
            lines.append("- [site](https://example.com/page)")
            lines.append("- [mail](mailto:a@example.com)")
            lines.append("- [top](#heading)")
            lines.append(f"A demo goes here: {VIDEO_PLACEHOLDER}")
            lines.append(f"- [video]({VIDEO_PLACEHOLDER})")
            markdown = "\n".join(lines) + "\n"

            links = extract_repo_links(markdown, VIDEO_PLACEHOLDER)

            # Only the named repository-relative links are kept, fragment-stripped,
            # in order; the external, anchor and placeholder links are excluded.
            assert [link.path for link in links] == case.names, (
                f"extracted paths {[link.path for link in links]} != {case.names}"
            )
            assert all(VIDEO_PLACEHOLDER not in link.target for link in links), (
                "the Video_Placeholder must never be kept as a link"
            )

            missing = unresolved_links(links, repo_root)
            expected_missing = [
                name for name, exists in zip(case.names, case.existing, strict=True) if not exists
            ]
            assert [link.path for link in missing] == expected_missing, (
                f"unresolved {[link.path for link in missing]} != {expected_missing}"
            )
            # No link failure exactly when every named link exists on disk.
            assert (missing == []) == all(case.existing), (
                f"no-failure={missing == []} but all-exist={all(case.existing)}"
            )

    run.property(prop, "Property 6: check-docs passes exactly when every repo link resolves")


# A tok/s number as it appears in prose: an integer or a short decimal.
_INT = st.integers(min_value=0, max_value=9999).map(str)


@st.composite
def number_strings(draw: st.DrawFn) -> str:
    """A clean numeric token: an integer or a decimal like `0.0360`."""
    if draw(st.booleans()):
        return draw(_INT)
    whole = draw(st.integers(0, 99))
    frac = draw(st.text(alphabet="0123456789", min_size=1, max_size=4))
    return f"{whole}.{frac}"


@dataclass(frozen=True)
class NumberCase:
    numbers: list[str]  # the tok/s numbers embedded in the README, in order
    present: list[bool]  # per number: whether it is placed in the benchmarks text


@st.composite
def number_cases(draw: st.DrawFn) -> NumberCase:
    numbers = draw(st.lists(number_strings(), max_size=6))
    present = [draw(st.booleans()) for _ in numbers]
    return NumberCase(numbers=numbers, present=present)


# Feature: m10-docs-refresh, Property 7: check-docs passes exactly when every
# README tok/s number is backed
# **Validates: Requirements 6.4**
def property_7_numbers_backed(run: Run) -> None:
    @PBT
    @given(number_cases())
    def prop(case: NumberCase) -> None:
        readme_lines = ["# README", "", "Some prose with no throughput figure."]
        for number in case.numbers:
            readme_lines.append(f"Decode runs at {number} tok/s on this host.")
        readme = "\n".join(readme_lines) + "\n"

        included = [number for number, keep in zip(case.numbers, case.present, strict=True) if keep]
        benchmarks_text = "benchmarks: " + " | ".join(included) + "\n"

        extracted = extract_tok_s_numbers(readme)
        assert extracted == case.numbers, (
            f"extract_tok_s_numbers {extracted} != embedded {case.numbers}"
        )

        unmatched = unmatched_numbers(extracted, benchmarks_text)
        # No number failure exactly when every extracted number is a verbatim
        # substring of the benchmarks text.
        assert (unmatched == []) == all(n in benchmarks_text for n in extracted), (
            f"no-failure={unmatched == []} but all-present="
            f"{all(n in benchmarks_text for n in extracted)}"
        )
        assert all(n not in benchmarks_text for n in unmatched), (
            f"unmatched {unmatched} contains a number present in the benchmarks text"
        )

    run.property(prop, "Property 7: check-docs passes exactly when every tok/s number is backed")


def examples(run: Run) -> None:
    """Fixed unit examples for the four pure helpers."""
    with tempfile.TemporaryDirectory() as directory:
        repo_root = Path(directory)
        (repo_root / "docs").mkdir()
        (repo_root / "docs" / "benchmarks.md").write_text("x", encoding="utf-8")

        markdown = (
            "See [the benchmarks](docs/benchmarks.md#results) for detail.\n"
            "The [missing doc](docs/nope.md) is gone.\n"
            "An [external site](https://example.com) and a [bare anchor](#top).\n"
            f"Demo video: [here]({VIDEO_PLACEHOLDER})\n"
        )
        links = extract_repo_links(markdown, VIDEO_PLACEHOLDER)

        # The external link, the bare anchor and the placeholder are all ignored.
        run.check(
            [link.path for link in links] == ["docs/benchmarks.md", "docs/nope.md"],
            f"only two repo-relative links should be kept, got {[link.path for link in links]}",
        )
        run.check(
            all(VIDEO_PLACEHOLDER not in link.target for link in links),
            "the Video_Placeholder must never be flagged as a link",
        )

        missing = unresolved_links(links, repo_root)
        # The existing benchmarks link (fragment stripped) resolves; the missing one does not.
        run.check(
            [link.path for link in missing] == ["docs/nope.md"],
            f"only the missing repo-relative link should be unresolved, got {missing}",
        )

    # A present and an absent tok/s number.
    readme = "Prefill 42.0 tok/s and decode 0.0360 tok/s here.\n"
    benchmarks = "patched decode 0.0360 tok/s, stock 0.00123 tok/s\n"
    numbers = extract_tok_s_numbers(readme)
    run.check(
        numbers == ["42.0", "0.0360"],
        f"extract_tok_s_numbers should read both numbers verbatim, got {numbers}",
    )
    unmatched = unmatched_numbers(numbers, benchmarks)
    run.check(
        unmatched == ["42.0"],
        f"only the absent number should be unmatched, got {unmatched}",
    )


def _run_check_docs(readme_text: str, benchmarks_text: str, existing: list[str]) -> tuple[int, str]:
    """Write a temp README/benchmarks pair and run `main` over it, capturing stdout.

    `existing` names the repository-relative files to create under the temp
    directory (the README's own directory, which `main` uses as the repo root),
    so a link to a created name resolves and a link to an absent one does not.
    Returns the exit code and the captured standard output.
    """
    with tempfile.TemporaryDirectory() as directory:
        repo_root = Path(directory)
        for name in existing:
            target = repo_root / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text("x", encoding="utf-8")
        readme_path = repo_root / "README.md"
        readme_path.write_text(readme_text, encoding="utf-8")
        benchmarks_path = repo_root / "benchmarks.md"
        benchmarks_path.write_text(benchmarks_text, encoding="utf-8")
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            code = check_docs_main(
                ["--readme", str(readme_path), "--benchmarks", str(benchmarks_path)]
            )
        return code, buffer.getvalue()


@dataclass(frozen=True)
class MainCase:
    """A README/benchmarks pair: named links (some existing) and tok/s numbers."""

    names: list[str]  # distinct repository-relative file names the README links
    existing: list[bool]  # per name: whether the file is created under the repo root
    numbers: list[str]  # the tok/s numbers embedded in the README, in order
    present: list[bool]  # per number: whether it is placed in the benchmarks text


@st.composite
def main_cases(draw: st.DrawFn) -> MainCase:
    names = draw(st.lists(_WORD.map(lambda w: f"{w}.md"), max_size=4, unique=True))
    existing = [draw(st.booleans()) for _ in names]
    numbers = draw(st.lists(number_strings(), max_size=4))
    present = [draw(st.booleans()) for _ in numbers]
    return MainCase(names=names, existing=existing, numbers=numbers, present=present)


# Feature: m10-docs-refresh, Property 8: check-docs exit code mirrors the findings
# **Validates: Requirements 6.2, 6.3, 6.4**
def property_8_exit_code_mirrors_findings(run: Run) -> None:
    @PBT
    @given(main_cases())
    def prop(case: MainCase) -> None:
        readme_lines = ["# README", ""]
        for name, has_link in zip(case.names, case.existing, strict=True):
            # The display text differs from the target so a diagnostic naming the
            # path is unambiguous; `has_link` is only used to decide existence.
            _ = has_link
            readme_lines.append(f"- [doc {name}]({name})")
        for number in case.numbers:
            readme_lines.append(f"Decode runs at {number} tok/s on this host.")
        readme = "\n".join(readme_lines) + "\n"

        included = [n for n, keep in zip(case.numbers, case.present, strict=True) if keep]
        benchmarks = "benchmarks: " + " | ".join(included) + "\n"

        existing_names = [n for n, keep in zip(case.names, case.existing, strict=True) if keep]
        code, output = _run_check_docs(readme, benchmarks, existing_names)

        all_links_resolve = all(case.existing)
        all_numbers_backed = all(n in benchmarks for n in case.numbers)
        clean = all_links_resolve and all_numbers_backed

        lines = output.splitlines()
        if clean:
            assert code == 0, f"a clean pair must exit 0, got {code}; output:\n{output}"
            assert lines == [SUCCESS_LINE], (
                f"a clean pair must print exactly one success line, got {lines!r}"
            )
        else:
            assert code != 0, f"a pair with a failure must exit non-zero, got {code}"
            assert SUCCESS_LINE not in lines, (
                f"a failing pair must not print the success line, got {lines!r}"
            )

    run.property(prop, "Property 8: check-docs exit code mirrors the findings")


def main_examples(run: Run) -> None:
    """Fixed unit examples driving `main` over temp README/benchmarks pairs."""
    # A good pair: the one link resolves and the one tok/s number is backed.
    good_readme = (
        "# README\n\n"
        "See [the benchmarks](docs/benchmarks.md) for detail.\n"
        "Decode runs at 0.0360 tok/s here.\n"
    )
    good_benchmarks = "patched decode 0.0360 tok/s on this host\n"
    code, output = _run_check_docs(good_readme, good_benchmarks, ["docs/benchmarks.md"])
    run.check(code == 0, f"a good pair should exit 0, got {code}; output:\n{output}")
    run.check(
        output.splitlines() == [SUCCESS_LINE],
        f"a good pair should print exactly the success line, got {output!r}",
    )

    # A broken link: the referenced file does not exist, and no number is used.
    broken_readme = "# README\n\nThe [missing doc](docs/nope.md) is gone.\n"
    code, output = _run_check_docs(broken_readme, "benchmarks\n", [])
    run.check(code != 0, f"a broken link should exit non-zero, got {code}")
    run.check(
        "docs/nope.md" in output and SUCCESS_LINE not in output,
        f"the broken-link diagnostic should name the missing path, got {output!r}",
    )

    # An unbacked number: the tok/s figure is absent from the benchmarks text.
    unbacked_readme = "# README\n\nDecode runs at 99.9 tok/s here.\n"
    unbacked_benchmarks = "patched decode 0.0360 tok/s on this host\n"
    code, output = _run_check_docs(unbacked_readme, unbacked_benchmarks, [])
    run.check(code != 0, f"an unbacked number should exit non-zero, got {code}")
    run.check(
        "99.9" in output and SUCCESS_LINE not in output,
        f"the unbacked-number diagnostic should name the number, got {output!r}",
    )

    # An unreadable path: a README that does not exist exits non-zero (R6.8).
    with tempfile.TemporaryDirectory() as directory:
        missing_readme = Path(directory) / "does-not-exist.md"
        benchmarks_path = Path(directory) / "benchmarks.md"
        benchmarks_path.write_text("benchmarks\n", encoding="utf-8")
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            code = check_docs_main(
                ["--readme", str(missing_readme), "--benchmarks", str(benchmarks_path)]
            )
        output = buffer.getvalue()
    run.check(code != 0, f"an unreadable README path should exit non-zero, got {code}")
    run.check(
        "does-not-exist.md" in output and SUCCESS_LINE not in output,
        f"the read-failure diagnostic should name the unreadable file, got {output!r}",
    )


def main() -> None:
    run = Run()
    examples(run)
    main_examples(run)
    property_6_links_resolve(run)
    property_7_numbers_backed(run)
    property_8_exit_code_mirrors_findings(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
