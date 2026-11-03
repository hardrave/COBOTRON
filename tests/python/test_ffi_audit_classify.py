"""Classification properties of the FFI_Audit (Requirement 12).

The FFI_Audit's two classification decisions are pure functions of a string,
shared with the audit driver in `test_ffi_audit.py`:

- `is_c_source(path)` decides whether a tracked path names a C source file,
  matching the `.c`/`.h` suffix case-insensitively (Requirement 12 criterion 1);
- `classify_call_target(kind, text)` decides whether a `CALL` target is a
  Library_Symbol, a program-id, or a Dynamic_Call (added by task 9.2).

This driver property-tests those helpers directly over generated inputs; it
needs no COBOL harness because the classification is pure string work. It uses
the shared `harness` (the `COBOTRON_PBT` fast/full profile, `Run`, `PBT`) and
ends with a single `finish`, so task 9.2 appends its property above `main`.
"""

from __future__ import annotations

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st
from test_ffi_audit import classify_call_target, is_c_source

# Filename characters that never affect the suffix decision: no "." so a chosen
# suffix is the only place a dot-extension can appear, no "/" so joining stays
# clean, no newline.
NAME_CHARS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"

# Suffixes spanning C sources in both cases, near misses, other source
# extensions, and degenerate endings. The expected answer is recomputed
# independently per generated path, so no suffix is privileged.
SUFFIXES = (
    "",  # no extension
    ".c",
    ".C",  # C source, both cases
    ".h",
    ".H",  # C header, both cases
    ".cob",
    ".cpy",
    ".CPY",  # COBOL sources
    ".py",
    ".md",
    ".txt",
    ".json",
    ".cc",
    ".cpp",
    ".hpp",
    ".hxx",  # other C-family extensions, not .c/.h
    ".ch",
    ".hc",  # the two letters, wrong order
    "c",
    "h",  # the letter with no dot
    ".",
    ".c.",  # a trailing dot after a C extension
    ".c ",
    ".h\t",  # trailing whitespace after a C extension
)


def ends_in_c_source(path: str) -> bool:
    """Oracle independent of `is_c_source`: last char `c`/`h` (either case) after a dot."""
    low = path.lower()
    return len(low) >= 2 and low[-2] == "." and low[-1] in ("c", "h")


@st.composite
def tracked_paths(draw: st.DrawFn) -> str:
    """A plausible tracked path: optional directories, a stem, one chosen suffix."""
    dirs = draw(st.lists(st.text(alphabet=NAME_CHARS, min_size=1, max_size=6), max_size=3))
    stem = draw(st.text(alphabet=NAME_CHARS, max_size=8))
    suffix = draw(st.sampled_from(SUFFIXES))
    name = stem + suffix
    return "/".join([*dirs, name]) if dirs else name


# Feature: m2-cobol-wrappers, Property 12: The FFI_Audit flags exactly the C-source files
def property_12_flags_c_sources(run: Run) -> None:
    """**Validates: Requirements 12.1**"""
    title = "Property 12: the FFI audit flags exactly the C-source files"

    @PBT
    @given(tracked_paths())
    def flags_iff_c_source(path: str) -> None:
        assert is_c_source(path) == ends_in_c_source(path), (
            f"is_c_source({path!r})={is_c_source(path)}, expected {ends_in_c_source(path)}"
        )

    run.property(flags_iff_c_source, title)


# Literal bodies spanning the decision boundary: lowercase-only names (library
# symbols), names with a trailing underscore (Fortran BLAS, like sgemv_), names
# carrying an uppercase letter (program-ids such as SYSTEM, BL-GEMV), letterless
# literals (digits, punctuation, empty), and mixed digit/underscore shapes.
LITERAL_BODIES = (
    "sgemv_",
    "sgemm_",
    "mmap",
    "open",
    "fflush",
    "clock_gettime",  # library
    "a",
    "z",
    "foo_bar",
    "x1",
    "with-dash",  # lowercase, letters present
    "SYSTEM",
    "BL-GEMV",
    "Open",
    "sGemv_",
    "ABC",
    "MixedCase",  # uppercase present
    "",
    "1",
    "123",
    "_",
    "__",
    "-",
    "0_9",
    "42_",
    "1-2",  # letterless or no-letter
)


def classify_oracle(kind: str, text: str) -> str:
    """Independent oracle: not a copy of `classify_call_target`'s structure.

    A target is "library" iff it is a quoted literal whose text has at least one
    letter and no letter is uppercase; a bare identifier is "dynamic"; anything
    else (an uppercase-bearing or letterless literal) is "program-id".
    """
    if kind == "identifier":
        return "dynamic"
    letters = [c for c in text if c.isalpha()]
    if letters and all(c.islower() for c in letters):
        return "library"
    return "program-id"


@st.composite
def call_targets(draw: st.DrawFn) -> tuple[str, str]:
    """A CALL target: a ("literal", body) from the boundary set or an ("identifier", name)."""
    kind = draw(st.sampled_from(("literal", "identifier")))
    if kind == "identifier":
        text = draw(st.text(alphabet=NAME_CHARS, min_size=1, max_size=12))
    else:
        text = draw(
            st.one_of(
                st.sampled_from(LITERAL_BODIES),
                st.text(alphabet=NAME_CHARS + "'", max_size=12),
            )
        )
    return kind, text


# Feature: m2-cobol-wrappers, Property 13: The FFI_Audit classifies a CALL target correctly
def property_13_classifies_call_targets(run: Run) -> None:
    """**Validates: Requirements 12.3, 12.7**"""
    title = "Property 13: the FFI audit classifies a CALL target correctly"

    @PBT
    @given(call_targets())
    def classifies_correctly(target: tuple[str, str]) -> None:
        kind, text = target
        got = classify_call_target(kind, text)
        expected = classify_oracle(kind, text)
        assert got == expected, (
            f"classify_call_target({kind!r}, {text!r})={got!r}, expected {expected!r}"
        )

    run.property(classifies_correctly, title)


def main() -> None:
    run = Run()
    property_12_flags_c_sources(run)
    property_13_classifies_call_targets(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
