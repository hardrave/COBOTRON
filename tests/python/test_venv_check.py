"""Tests for tools/venv_check.py: the lock-versus-venv comparison (Requirement 3)."""

from __future__ import annotations

from dataclasses import dataclass

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.venv_check import Mismatch, compare, normalize, parse_lock

SEGMENT = st.text(alphabet="abcdefghijklmnopqrstuvwxyz0123456789", min_size=1, max_size=6)
SEPARATOR = st.text(alphabet="-_.", min_size=1, max_size=2)
VERSION = st.lists(st.integers(0, 30).map(str), min_size=1, max_size=4).map(".".join)
KNOWN = ["torch", "numpy", "typing-extensions", "nvidia-cuda-runtime-cu12", "MarkupSafe"]
STATES = ("same", "different", "lock-only", "installed-only")


@st.composite
def spelling(draw: st.DrawFn, canonical: str) -> str:
    """An arbitrary spelling of a normalised name: random case, any separator run."""
    out = []
    for i, part in enumerate(canonical.split("-")):
        if i:
            out.append(draw(SEPARATOR))
        flips = draw(st.lists(st.booleans(), min_size=len(part), max_size=len(part)))
        out.append("".join(c.upper() if f else c for c, f in zip(part, flips, strict=True)))
    return "".join(out)


@st.composite
def canonical_name(draw: st.DrawFn) -> str:
    known = st.sampled_from(KNOWN).map(normalize)
    built = st.lists(SEGMENT, min_size=1, max_size=3).map("-".join)
    return draw(st.one_of(known, built).filter(lambda n: n != "pip"))


@dataclass(frozen=True)
class Case:
    lock: dict[str, str]
    installed: dict[str, str]
    expected: list[Mismatch]


@st.composite
def cases(draw: st.DrawFn) -> Case:
    """A lock map, an installed map, and the mismatches the model predicts.

    Each normalised name gets one state; versions on torch may carry `+cpu`
    on either side; `pip` may appear on either side at any version.
    """
    names = draw(st.lists(canonical_name(), max_size=12, unique=True))
    lock: dict[str, str] = {}
    installed: dict[str, str] = {}
    expected: list[Mismatch] = []

    def label(name: str, version: str) -> str:
        if name == "torch" and draw(st.booleans()):
            return version + "+cpu"
        return version

    for name in names:
        state = draw(st.sampled_from(STATES))
        pinned = draw(VERSION)
        have = pinned
        if state == "different":
            have = draw(VERSION.filter(lambda v, p=pinned: v != p))
        if state != "installed-only":
            lock[draw(spelling(name))] = label(name, pinned)
        if state != "lock-only":
            installed[draw(spelling(name))] = label(name, have)
        if state == "different":
            expected.append(Mismatch(name, pinned, have))
        elif state == "lock-only":
            expected.append(Mismatch(name, pinned, None))
        elif state == "installed-only":
            expected.append(Mismatch(name, None, have))

    for side in (lock, installed):
        if draw(st.booleans()):
            side[draw(spelling("pip"))] = draw(VERSION)

    # Dict order must not matter: shuffle the insertion order of both maps.
    lock = dict(draw(st.permutations(list(lock.items()))))
    installed = dict(draw(st.permutations(list(installed.items()))))
    expected.sort(key=lambda m: m.name)
    return Case(lock, installed, expected)


# Feature: m1-toolchain-conversion, Property 18: venv comparison reports exactly the differences
# **Validates: Requirements 3.2, 3.4, 3.5**
@PBT
@given(cases())
def property_18_compare_reports_exactly_the_differences(case: Case) -> None:
    got = compare(case.lock, case.installed)
    assert got == case.expected, f"compare returned {got!r}, model expects {case.expected!r}"
    text = "".join(f"{name}=={version}\n" for name, version in case.lock.items())
    assert parse_lock(text) == case.lock, "parse_lock does not read back the rendered lock"
    for m in got:
        pinned = m.pinned if m.pinned is not None else "not pinned"
        installed = m.installed if m.installed is not None else "missing"
        assert m.line() == f"MISMATCH {m.name} pinned={pinned} installed={installed}", m.line()


def examples(run: Run) -> None:
    run.check(compare({}, {}) == [], "empty lock and venv compare equal")
    run.check(
        compare({"torch": "2.6.0", "pip": "24.0"}, {"Torch": "2.6.0+cpu"}) == [],
        "torch +cpu label and pip are ignored",
    )
    got = compare({"Typing_Extensions": "4.12.2"}, {"typing.extensions": "4.12.1"})
    run.check(
        [m.line() for m in got] == ["MISMATCH typing-extensions pinned=4.12.2 installed=4.12.1"],
        f"different version line: {got!r}",
    )
    got = compare({"numpy": "2.2.3"}, {"ruff": "0.9.6"})
    run.check(
        [m.line() for m in got]
        == [
            "MISMATCH numpy pinned=2.2.3 installed=missing",
            "MISMATCH ruff pinned=not pinned installed=0.9.6",
        ],
        f"missing and not-pinned lines: {got!r}",
    )
    run.check(
        parse_lock("# comment\n\nnumpy==2.2.3\n") == {"numpy": "2.2.3"},
        "parse_lock skips comments and blank lines",
    )
    try:
        parse_lock("numpy>=2\n")
        rejected = False
    except ValueError:
        rejected = True
    run.check(rejected, "parse_lock rejects a line that is not name==version")


def main() -> None:
    run = Run()
    examples(run)
    run.property(
        property_18_compare_reports_exactly_the_differences,
        "Property 18: venv comparison reports exactly the differences",
    )
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
