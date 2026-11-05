"""Comparison_Tool: compare a Raw_Float32_Dump against a .npy reference (Requirement 14).

A Raw_Float32_Dump is a headerless file of contiguous little-endian float32
values, the format the COBOL test drivers write. The reference is a numpy
`.npy` array. The tool reads the dump as `<f4`, reads the reference with
`numpy.load`, and, when the element counts match, compares the values under
`numpy.allclose(actual, expected, rtol, atol)`. It exits 0 only when every
value is within tolerance.

Order of operations matters and is fixed by the requirement:

1. Parse `--rtol`/`--atol` first; a negative or unparseable value is rejected
   before any file is opened (R14.5, R14.7).
2. Open and read both paths; an open/read error or an invalid `.npy` is
   rejected before any comparison (R14.6).
3. Compare element counts; a mismatch is reported without comparing values
   (R14.1, R14.2).
4. Compare under `allclose`; on a failure report the largest absolute
   difference, the largest relative difference, and the flat index of the
   largest absolute difference (R14.3, R14.4).
"""

from __future__ import annotations

import math
import sys
from pathlib import Path

import numpy as np

DEFAULT_RTOL = 1e-5
DEFAULT_ATOL = 1e-8

EXIT_OK = 0
EXIT_FAIL = 1


class ComparisonError(Exception):
    """A malformed input: a bad tolerance, an unreadable path, or a count mismatch.

    The tool catches it, prints its message, and exits non-zero without
    comparing any values.
    """


def parse_tolerance(name: str, text: str) -> float:
    """Parse a tolerance string, rejecting a negative or non-finite value (R14.7).

    `name` is `--rtol` or `--atol`, used only in the error message. A value
    that `float()` cannot parse, or that is NaN, infinite, or below zero, is
    not a parseable non-negative real number and raises `ComparisonError`.
    """
    try:
        value = float(text)
    except (TypeError, ValueError) as reason:
        raise ComparisonError(
            f"{name} is not a parseable non-negative real number: {text!r} ({reason})"
        ) from reason
    if not math.isfinite(value) or value < 0.0:
        raise ComparisonError(f"{name} is not a parseable non-negative real number: {text!r}")
    return value


def read_dump(path: str | Path) -> np.ndarray:
    """Read a Raw_Float32_Dump as contiguous little-endian float32 values (R14.1)."""
    try:
        return np.fromfile(path, dtype="<f4")
    except OSError as reason:
        raise ComparisonError(f"cannot read dump path {path}: {reason}") from reason


def read_reference(path: str | Path) -> np.ndarray:
    """Read the reference with `numpy.load`, rejecting an unreadable or invalid file (R14.6)."""
    try:
        array = np.load(path, allow_pickle=False)
    except OSError as reason:
        raise ComparisonError(f"cannot read reference path {path}: {reason}") from reason
    except (ValueError, EOFError) as reason:
        raise ComparisonError(
            f"reference path {path} is not a valid .npy array: {reason}"
        ) from reason
    return np.ascontiguousarray(array).ravel()


def compare(
    dump_path: str | Path,
    ref_path: str | Path,
    rtol: float,
    atol: float,
) -> tuple[bool, str]:
    """Compare a dump against a reference. Returns (within_tolerance, report_line).

    Raises `ComparisonError` on a count mismatch or an unreadable input, so no
    comparison is reported for a malformed input (R14.2, R14.6).
    """
    actual = read_dump(dump_path)
    expected = read_reference(ref_path)

    if actual.size != expected.size:
        raise ComparisonError(
            f"count mismatch: dump has {actual.size} values, reference has {expected.size}"
        )

    within = bool(np.allclose(actual, expected, rtol=rtol, atol=atol))
    if within:
        return True, f"{actual.size} values within tolerance (rtol={rtol}, atol={atol})"

    a = actual.astype(np.float64)
    e = expected.astype(np.float64)
    diff = np.abs(a - e)
    idx = int(diff.argmax())
    max_abs = float(diff[idx])

    denom = np.abs(e)
    rel = np.zeros_like(diff)
    nonzero = denom != 0.0
    rel[nonzero] = diff[nonzero] / denom[nonzero]
    rel[(~nonzero) & (diff != 0.0)] = np.inf
    max_rel = float(rel.max()) if rel.size else 0.0

    report = (
        f"outside tolerance: max_abs_diff={max_abs!r} at index {idx}, "
        f"max_rel_diff={max_rel!r} (rtol={rtol}, atol={atol})"
    )
    return False, report


USAGE = "usage: tools.compare_dump [-h] [--rtol RTOL] [--atol ATOL] dump reference"


class _Parsed:
    def __init__(self) -> None:
        self.dump: str | None = None
        self.reference: str | None = None
        self.rtol: str = repr(DEFAULT_RTOL)
        self.atol: str = repr(DEFAULT_ATOL)


def parse_args(argv: list[str]) -> _Parsed:
    """Parse argv by hand so a negative tolerance like `--rtol -1e-3` reaches the validator.

    argparse would treat `-1e-3` as an option string and raise its own usage
    error; the requirement wants the negative value reported and rejected
    through the tool's own path (R14.7). Raises `ComparisonError` on a usage
    problem.
    """
    args = _Parsed()
    positionals: list[str] = []
    tokens = list(argv)
    i = 0
    while i < len(tokens):
        token = tokens[i]
        if token in ("-h", "--help"):
            print(USAGE, flush=True)
            sys.exit(EXIT_OK)
        for name, attr in (("--rtol", "rtol"), ("--atol", "atol")):
            if token == name:
                if i + 1 >= len(tokens):
                    raise ComparisonError(f"{name} requires a value")
                setattr(args, attr, tokens[i + 1])
                i += 2
                break
            if token.startswith(name + "="):
                setattr(args, attr, token[len(name) + 1 :])
                i += 1
                break
        else:
            if token.startswith("--"):
                raise ComparisonError(f"unknown option: {token}")
            positionals.append(token)
            i += 1
            continue
        continue
    if len(positionals) != 2:
        raise ComparisonError(
            f"expected a dump path and a reference path, got {len(positionals)} positional "
            f"argument(s). {USAGE}"
        )
    args.dump, args.reference = positionals
    return args


def main(argv: list[str] | None = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    try:
        args = parse_args(argv)
        # Tolerances first, before any file is opened (R14.5, R14.7).
        rtol = parse_tolerance("--rtol", args.rtol)
        atol = parse_tolerance("--atol", args.atol)
        within, report = compare(args.dump, args.reference, rtol, atol)
    except ComparisonError as error:
        print(f"COMPARE-DUMP: {error}", flush=True)
        return EXIT_FAIL
    print(f"COMPARE-DUMP: {report}", flush=True)
    return EXIT_OK if within else EXIT_FAIL


if __name__ == "__main__":
    sys.exit(main())
