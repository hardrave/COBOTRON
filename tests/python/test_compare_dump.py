"""Tests for tools/compare_dump.py: the Comparison_Tool (Requirement 14).

Sections, run in this order by `main`:
- examples: a within-tolerance pass, an out-of-tolerance fail with the
  reported diffs, and each malformed-input rejection (count mismatch,
  unreadable/invalid paths, bad tolerances);
- Property 5 (task 2.2): over equal-length float32 pairs and non-negative
  tolerances straddling the pass/fail band, the tool exits 0 iff
  `numpy.allclose` is true, and on a false verdict reports the true largest
  absolute diff, largest relative diff, and the flat index of the largest
  absolute diff;
- Property 6 (task 2.3): over count mismatches, unreadable/invalid paths, and
  negative/non-finite/unparseable tolerance strings, the tool exits non-zero
  and emits no allclose verdict ('within tolerance'/'outside tolerance').

The tool is driven in-process through `compare_dump.main`, capturing stdout,
so each case is fast. Inputs are written into a per-run temp directory; no
committed fixture is read or written.
"""

from __future__ import annotations

import contextlib
import io
import tempfile
from pathlib import Path

import numpy as np
from harness import PBT, Run, driver_name
from hypothesis import example, given
from hypothesis import strategies as st

from tools import compare_dump  # noqa: I001


def run_tool(argv: list[str]) -> tuple[int, str]:
    """Run `compare_dump.main(argv)` in-process, returning (exit_code, stdout)."""
    buffer = io.StringIO()
    with contextlib.redirect_stdout(buffer):
        code = compare_dump.main(argv)
    return code, buffer.getvalue()


def write_dump(path: Path, values: np.ndarray) -> Path:
    """Write `values` as a headerless little-endian float32 Raw_Float32_Dump."""
    values.astype("<f4").tofile(path)
    return path


def write_npy(path: Path, values: np.ndarray) -> Path:
    np.save(path, values.astype(np.float32))
    return path  # np.save appends .npy if missing; callers pass an explicit .npy name


# --- examples -------------------------------------------------------------


def examples(run: Run) -> None:
    with tempfile.TemporaryDirectory(prefix="cobotron-compare-dump-") as tmp:
        root = Path(tmp)

        # Within-tolerance pass: a small perturbation under the defaults (R14.3).
        base = np.array([0.0, 1.0, -2.5, 1234.5, -0.001], dtype=np.float32)
        near = base + np.array([0.0, 1e-7, -1e-7, 1e-3, 1e-9], dtype=np.float32)
        dump = write_dump(root / "pass.dump", near)
        ref = write_npy(root / "pass.npy", base)
        code, out = run_tool([str(dump), str(ref)])
        run.check(code == 0, f"within-tolerance pass exited {code}, expected 0; output {out!r}")
        run.check("within tolerance" in out, f"pass output lacks 'within tolerance': {out!r}")

        # Out-of-tolerance fail reporting the true diffs (R14.4).
        actual = np.array([1.0, 2.0, 3.0, 4.0], dtype=np.float32)
        expected = np.array([1.0, 2.0, 3.5, 4.0], dtype=np.float32)
        dump = write_dump(root / "fail.dump", actual)
        ref = write_npy(root / "fail.npy", expected)
        code, out = run_tool([str(dump), str(ref), "--rtol", "0", "--atol", "0"])
        run.check(code != 0, f"out-of-tolerance fail exited {code}, expected non-zero")
        run.check("outside tolerance" in out, f"fail output lacks 'outside tolerance': {out!r}")
        run.check("at index 2" in out, f"fail output names wrong index: {out!r}")
        # largest abs diff is |3.0 - 3.5| = 0.5; largest rel diff is 0.5/3.5.
        run.check("0.5" in out, f"fail output lacks the largest absolute diff 0.5: {out!r}")

        # Count mismatch: reported without comparing (R14.2).
        dump = write_dump(root / "count.dump", np.arange(5, dtype=np.float32))
        ref = write_npy(root / "count.npy", np.arange(3, dtype=np.float32))
        code, out = run_tool([str(dump), str(ref)])
        run.check(code != 0, f"count mismatch exited {code}, expected non-zero")
        run.check("count mismatch" in out, f"count-mismatch output unexpected: {out!r}")
        run.check("5" in out and "3" in out, f"count-mismatch output lacks both counts: {out!r}")

        # Unreadable dump path (R14.6).
        ref = write_npy(root / "ok.npy", np.arange(4, dtype=np.float32))
        code, out = run_tool([str(root / "missing.dump"), str(ref)])
        run.check(code != 0, f"missing dump exited {code}, expected non-zero")
        run.check("dump path" in out, f"missing-dump output lacks 'dump path': {out!r}")

        # Unreadable reference path (R14.6).
        dump = write_dump(root / "ok.dump", np.arange(4, dtype=np.float32))
        code, out = run_tool([str(dump), str(root / "missing.npy")])
        run.check(code != 0, f"missing reference exited {code}, expected non-zero")
        run.check("reference path" in out, f"missing-reference output lacks the phrase: {out!r}")

        # Invalid .npy reference (R14.6): a file that is not a numpy array.
        bad_npy = root / "bad.npy"
        bad_npy.write_bytes(b"this is not a numpy file\x00\x01\x02")
        dump = write_dump(root / "ok2.dump", np.arange(4, dtype=np.float32))
        code, out = run_tool([str(dump), str(bad_npy)])
        run.check(code != 0, f"invalid .npy exited {code}, expected non-zero")
        run.check("not a valid .npy" in out, f"invalid-.npy output unexpected: {out!r}")

        # Negative tolerance (R14.7): rejected before reading arrays.
        dump = write_dump(root / "tol.dump", np.arange(4, dtype=np.float32))
        ref = write_npy(root / "tol.npy", np.arange(4, dtype=np.float32))
        code, out = run_tool([str(dump), str(ref), "--rtol", "-1e-3"])
        run.check(code != 0, f"negative rtol exited {code}, expected non-zero")
        run.check("--rtol" in out, f"negative-rtol output lacks '--rtol': {out!r}")

        code, out = run_tool([str(dump), str(ref), "--atol", "-5"])
        run.check(code != 0, f"negative atol exited {code}, expected non-zero")
        run.check("--atol" in out, f"negative-atol output lacks '--atol': {out!r}")

        # Unparseable tolerance (R14.7).
        code, out = run_tool([str(dump), str(ref), "--rtol", "not-a-number"])
        run.check(code != 0, f"unparseable rtol exited {code}, expected non-zero")
        run.check("--rtol" in out, f"unparseable-rtol output lacks '--rtol': {out!r}")

        # NaN/inf tolerances are not non-negative real numbers (R14.7).
        for bad in ("nan", "inf"):
            code, out = run_tool([str(dump), str(ref), "--atol", bad])
            run.check(code != 0, f"--atol {bad} exited {code}, expected non-zero")


# --- Property 5 -----------------------------------------------------------


# A float32-representable spread of values and tolerances. `width=32` keeps
# every drawn float exactly representable as float32, so the arrays the tool
# reads back from disk equal the ones generated here bit for bit.
FLOATS = st.floats(min_value=-1e4, max_value=1e4, allow_nan=False, allow_infinity=False, width=32)
TOL = st.floats(min_value=0.0, max_value=1e-2, allow_nan=False, allow_infinity=False)


@st.composite
def cases(draw: st.DrawFn) -> tuple[np.ndarray, np.ndarray, float, float]:
    """Equal-length float32 pairs and non-negative rtol/atol straddling the band.

    `band` scales the per-element perturbation from zero up past the tolerance
    ceiling, so across examples some pairs fall inside tolerance (pass) and
    some outside (fail).
    """
    n = draw(st.integers(min_value=1, max_value=64))
    expected = np.array(draw(st.lists(FLOATS, min_size=n, max_size=n)), dtype=np.float32)
    band = draw(st.floats(min_value=0.0, max_value=1e2, allow_nan=False, allow_infinity=False,
                          width=32))  # fmt: skip
    deltas = np.array(
        draw(st.lists(st.floats(min_value=-band, max_value=band, allow_nan=False,
                                allow_infinity=False, width=32), min_size=n, max_size=n)),
        dtype=np.float32,
    )  # fmt: skip
    actual = (expected + deltas).astype(np.float32)
    return actual, expected, draw(TOL), draw(TOL)


def expected_fail_report(actual: np.ndarray, expected: np.ndarray) -> tuple[int, float, float]:
    """Recompute the tool's reported diffs independently, in the tool's float64 order."""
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
    return idx, max_abs, max_rel


# Property 5: The Comparison_Tool agrees with numpy allclose
# **Validates: Requirements 14.3, 14.4**
def property_5_agrees_with_allclose(run: Run) -> None:
    """The tool exits 0 iff `numpy.allclose` is true; a fail reports the true diffs."""
    title = "Property 5: The Comparison_Tool agrees with numpy allclose"
    with tempfile.TemporaryDirectory(prefix="cobotron-compare-prop5-") as tmp:
        root = Path(tmp)
        dump_path = root / "prop5.dump"
        ref_path = root / "prop5.npy"

        @PBT
        @given(cases())
        # A guaranteed pass (no perturbation) and a guaranteed fail (0.5 apart,
        # zero tolerance) pin both sides of the band regardless of the sampler.
        @example((np.zeros(1, np.float32), np.zeros(1, np.float32), 0.0, 0.0))
        @example((np.array([3.0], np.float32), np.array([3.5], np.float32), 0.0, 0.0))
        def prop(case: tuple[np.ndarray, np.ndarray, float, float]) -> None:
            actual, expected, rtol, atol = case
            write_dump(dump_path, actual)
            write_npy(ref_path, expected)
            code, out = run_tool(
                [str(dump_path), str(ref_path), "--rtol", repr(float(rtol)),
                 "--atol", repr(float(atol))]
            )  # fmt: skip
            where = f"rtol={rtol!r} atol={atol!r} n={actual.size}"
            truth = bool(np.allclose(actual, expected, rtol=float(rtol), atol=float(atol)))
            if truth:
                assert code == 0, f"{where}: allclose True but tool exited {code}: {out!r}"
                assert "within tolerance" in out, f"{where}: pass output unexpected: {out!r}"
            else:
                assert code != 0, f"{where}: allclose False but tool exited 0: {out!r}"
                assert "outside tolerance" in out, f"{where}: fail output unexpected: {out!r}"
                idx, max_abs, max_rel = expected_fail_report(actual, expected)
                assert f"at index {idx}" in out, f"{where}: wrong index; output {out!r}"
                assert repr(max_abs) in out, f"{where}: max_abs {max_abs!r} absent: {out!r}"
                assert repr(max_rel) in out, f"{where}: max_rel {max_rel!r} absent: {out!r}"

        run.property(prop, title)


# --- Property 6 -----------------------------------------------------------


# Values for the readable arrays in the malformed cases. `width=32` keeps every
# drawn float exactly representable as float32.
MALFORMED_FLOATS = st.floats(
    min_value=-1e3, max_value=1e3, allow_nan=False, allow_infinity=False, width=32
)

# Tolerance strings the tool must reject before comparing (R14.7): negative
# reals, non-finite values (NaN/inf are not non-negative real numbers), and
# strings `float()` cannot parse.
NEGATIVE_TOL = st.floats(min_value=1e-12, max_value=1e3, allow_nan=False, allow_infinity=False).map(
    lambda v: repr(-v)
)
NONFINITE_TOL = st.sampled_from(["nan", "inf", "-inf", "NaN", "Infinity", "-Infinity"])
UNPARSEABLE_TOL = st.sampled_from(
    ["", "abc", "not-a-number", "1.2.3", "0x1p3", "1,0", "--", "1e", "+", "1 2"]
)
BAD_TOL = st.one_of(NEGATIVE_TOL, NONFINITE_TOL, UNPARSEABLE_TOL)


def _arr(draw: st.DrawFn, lo: int = 1, hi: int = 32) -> np.ndarray:
    n = draw(st.integers(min_value=lo, max_value=hi))
    return np.array(draw(st.lists(MALFORMED_FLOATS, min_size=n, max_size=n)), dtype=np.float32)


@st.composite
def malformed_cases(draw: st.DrawFn) -> tuple:
    """Draw one malformed input: a count mismatch, a bad path, or a bad tolerance.

    Returns a tagged tuple the property materialises into files and an argv.
    The readable-array cases are built so that, were the tool to skip its
    guards, it would otherwise reach the `allclose` comparison -- so a passing
    assertion proves the guard fired, not that the input was trivially empty.
    """
    kind = draw(
        st.sampled_from(
            ["count", "missing_dump", "missing_ref", "invalid_npy", "bad_rtol", "bad_atol"]
        )
    )
    if kind == "count":
        n1 = draw(st.integers(min_value=1, max_value=32))
        n2 = draw(st.integers(min_value=1, max_value=32).filter(lambda x: x != n1))
        a = np.array(draw(st.lists(MALFORMED_FLOATS, min_size=n1, max_size=n1)), dtype=np.float32)
        b = np.array(draw(st.lists(MALFORMED_FLOATS, min_size=n2, max_size=n2)), dtype=np.float32)
        return ("count", a, b)
    if kind == "missing_dump":
        return ("missing_dump", _arr(draw))
    if kind == "missing_ref":
        return ("missing_ref", _arr(draw))
    if kind == "invalid_npy":
        # A non-empty byte string that is not a .npy array; the leading byte
        # rules out the `\x93NUMPY` magic so np.load always rejects it.
        raw = b"X" + draw(st.binary(min_size=0, max_size=64))
        return ("invalid_npy", _arr(draw), raw)
    # bad_rtol / bad_atol: equal readable arrays, one rejected tolerance string.
    return (kind, _arr(draw), draw(BAD_TOL))


# Property 6: The Comparison_Tool refuses malformed inputs without comparing
# **Validates: Requirements 14.2, 14.6, 14.7**
def property_6_refuses_malformed(run: Run) -> None:
    """Every malformed input exits non-zero and emits no allclose verdict."""
    title = "Property 6: The Comparison_Tool refuses malformed inputs without comparing"
    with tempfile.TemporaryDirectory(prefix="cobotron-compare-prop6-") as tmp:
        root = Path(tmp)
        dump_path = root / "prop6.dump"
        ref_path = root / "prop6.npy"

        @PBT
        @given(malformed_cases())
        # Pin one example of each kind so the sampler can never drop a category.
        @example(("count", np.zeros(1, np.float32), np.zeros(2, np.float32)))
        @example(("missing_dump", np.zeros(4, np.float32)))
        @example(("missing_ref", np.zeros(4, np.float32)))
        @example(("invalid_npy", np.zeros(4, np.float32), b"not a numpy file"))
        @example(("bad_rtol", np.zeros(4, np.float32), "-1e-3"))
        @example(("bad_atol", np.zeros(4, np.float32), "nan"))
        def prop(case: tuple) -> None:
            # Start each case from a clean slate so a "missing" path really is absent.
            for path in (dump_path, ref_path):
                if path.exists():
                    path.unlink()

            kind = case[0]
            if kind == "count":
                write_dump(dump_path, case[1])
                write_npy(ref_path, case[2])
                argv = [str(dump_path), str(ref_path)]
            elif kind == "missing_dump":
                write_npy(ref_path, case[1])
                argv = [str(dump_path), str(ref_path)]  # dump path left absent
            elif kind == "missing_ref":
                write_dump(dump_path, case[1])
                argv = [str(dump_path), str(ref_path)]  # reference path left absent
            elif kind == "invalid_npy":
                write_dump(dump_path, case[1])
                ref_path.write_bytes(case[2])
                argv = [str(dump_path), str(ref_path)]
            elif kind == "bad_rtol":
                write_dump(dump_path, case[1])
                write_npy(ref_path, case[1])
                argv = [str(dump_path), str(ref_path), "--rtol", case[2]]
            else:  # bad_atol
                write_dump(dump_path, case[1])
                write_npy(ref_path, case[1])
                argv = [str(dump_path), str(ref_path), "--atol", case[2]]

            code, out = run_tool(argv)
            where = f"kind={kind} argv={argv!r}"
            assert code != 0, f"{where}: malformed input exited 0, expected non-zero: {out!r}"
            assert "within tolerance" not in out, f"{where}: emitted a pass verdict: {out!r}"
            assert "outside tolerance" not in out, f"{where}: emitted a fail verdict: {out!r}"

        run.property(prop, title)


def main() -> None:
    run = Run()
    examples(run)
    property_5_agrees_with_allclose(run)
    property_6_refuses_malformed(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
