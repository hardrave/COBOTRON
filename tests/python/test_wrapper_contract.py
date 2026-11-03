"""Wrapper-contract property tests (M2, Requirement 9), driven through the thin
COBOL harnesses `build/blas-harness` and `build/platform-harness`.

The harnesses read one generated case from a binary input file, CALL a wrapper
ENTRY, and write the Result_Code(s) and outputs to a binary output file; this
driver packs/unpacks those fixed-length records with `struct` (little-endian on
x86-64, matching GnuCOBOL's BINARY-LONG=i32, COMP-1=f32, COMP-2=f64,
BINARY-DOUBLE UNSIGNED=u64). The record layouts are the ones documented at the
top of the two `*-harness.cob` sources.

Sections, run in order by `main`:

- Property 8: every wrapper entry, driven with a mix of valid and invalid
  arguments, leaves a Result_Code in RETURN-CODE that is exactly 0 or -1.

Task 8.2 appends a further property (output preservation) to this file; `main`
calls each property function and then the single `Run.finish` at the end.
"""

from __future__ import annotations

import os
import struct
import subprocess
import tempfile
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.checkpoint import REPO_ROOT

BUILD = REPO_ROOT / "build"
BLAS_HARNESS = BUILD / "blas-harness"
PLATFORM_HARNESS = BUILD / "platform-harness"
TMP_ROOT = BUILD / "test-tmp"

# Binary record layouts, from the harness sources.
# blas-harness input: 8 x i32 header + 8192 x f32; output: 3 x i32 + 4096 x f32.
BLAS_IN_FMT = "<8i8192f"
BLAS_OUT_FMT = "<3i4096f"
BLAS_DATA_N = 8192
# platform-harness input: 2 x i32 header + 4096-byte path.
PLAT_IN_FMT = "<ii4096s"
# platform-harness output header: rc1 rc2 rc3 ptrnull istty rows cols nbytes
# (8 x i32) + maplen (u64) + sec1 sec2 (2 x f64) + 65536-byte window.
PLAT_OUT_HEADER_FMT = "<8iQdd"
PLAT_OUT_SIZE = struct.calcsize(PLAT_OUT_HEADER_FMT) + 65536

# The wrapper argument bound from Requirements 1.1 / 2.1 (1..128256); one past it
# is an invalid dimension.
TOO_BIG = 128257

# Sentinels the two harnesses pre-write into their output buffers before a
# CALL, so a failed operation (which must leave its outputs untouched) is
# observable as the sentinel surviving unchanged in the output record:
#  - blas-harness fills the GEMV/GEMM output buffer with -999.5 (exact in f32);
#  - platform-harness pre-sets PF-MAP-FILE's length to 123456789 and its
#    out-pointer to NULL (reported as ptrnull=1), and PF-TERM-SIZE's rows/cols
#    to -12345.
BLAS_SENTINEL = -999.5
MAP_LEN_SENTINEL = 123456789
TERM_SENTINEL = -12345


def build_harnesses(run: Run) -> bool:
    """Build both harness binaries with make; a build failure is a check failure."""
    proc = subprocess.run(
        ["make", "build/blas-harness", "build/platform-harness"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    ok = run.check(
        proc.returncode == 0 and BLAS_HARNESS.is_file() and PLATFORM_HARNESS.is_file(),
        f"building the harnesses failed (rc {proc.returncode})\n{proc.stdout}{proc.stderr}",
    )
    return ok


def run_blas_out(
    tmp: Path,
    op: int,
    flags: int,
    m: int,
    k: int,
    n: int,
    a: list[float],
    b: list[float],
    outcnt: int,
) -> tuple[int, list[float]]:
    """Pack one blas-harness case, run it, return (Result_Code, output floats).

    The output floats are the first `outcnt` entries of the result buffer
    (GEMV y / GEMM C), so a failed call can be checked against the -999.5
    sentinel the harness pre-filled them with.
    """
    data = [*a, *b]
    data += [0.0] * (BLAS_DATA_N - len(data))
    record = struct.pack(BLAS_IN_FMT, op, flags, m, k, n, len(a), len(b), outcnt, *data)
    out = _run_harness(BLAS_HARNESS, tmp, record, struct.calcsize(BLAS_OUT_FMT))
    rc, _threads, _cnt = struct.unpack_from("<3i", out, 0)
    floats = list(struct.unpack_from(f"<{outcnt}f", out, struct.calcsize("<3i")))
    return rc, floats


def run_blas(
    tmp: Path,
    op: int,
    flags: int,
    m: int,
    k: int,
    n: int,
    a: list[float],
    b: list[float],
    outcnt: int,
) -> int:
    """Pack one blas-harness case, run it, and return the wrapper's Result_Code."""  # noqa: E501
    rc, _out = run_blas_out(tmp, op, flags, m, k, n, a, b, outcnt)
    return rc


def run_platform_out(tmp: Path, op: int, path: bytes = b"") -> dict[str, int | float]:
    """Pack one platform-harness case, run it, return the decoded output header.

    Keys: rc1, rc2, rc3, ptrnull, istty, rows, cols, nbytes, maplen, sec1, sec2
    (the fields documented at the top of platform-harness.cob).
    """
    record = struct.pack(PLAT_IN_FMT, op, len(path), path[:4096])
    out = _run_harness(PLATFORM_HARNESS, tmp, record, PLAT_OUT_SIZE)
    fields = struct.unpack_from(PLAT_OUT_HEADER_FMT, out, 0)
    keys = (
        "rc1",
        "rc2",
        "rc3",
        "ptrnull",
        "istty",
        "rows",
        "cols",
        "nbytes",
        "maplen",
        "sec1",
        "sec2",
    )
    return dict(zip(keys, fields, strict=True))


def run_platform(tmp: Path, op: int, path: bytes = b"") -> tuple[int, int, int]:
    """Pack one platform-harness case, run it, return (rc1, rc2, rc3)."""
    decoded = run_platform_out(tmp, op, path)
    return decoded["rc1"], decoded["rc2"], decoded["rc3"]


def _run_harness(binary: Path, tmp: Path, record: bytes, out_size: int) -> bytes:
    in_path = tmp / "harness-in.bin"
    out_path = tmp / "harness-out.bin"
    in_path.write_bytes(record)
    if out_path.exists():
        out_path.unlink()
    env = {
        **os.environ,
        "COBOTRON_HARNESS_IN": str(in_path),
        "COBOTRON_HARNESS_OUT": str(out_path),
        "OPENBLAS_NUM_THREADS": "1",
    }
    proc = subprocess.run(
        [str(binary)],
        cwd=REPO_ROOT,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        check=False,
        timeout=30,
    )
    if proc.returncode != 0:
        raise AssertionError(
            f"{binary.name} exited {proc.returncode}: "
            f"{proc.stdout.decode('latin-1')}{proc.stderr.decode('latin-1')}"
        )
    raw = out_path.read_bytes()
    if len(raw) < out_size:
        raise AssertionError(f"{binary.name} wrote {len(raw)} bytes, expected {out_size}")
    return raw


def _clamp(x: int) -> int:
    """A safe small buffer dimension even when the header dimension is invalid."""
    return x if 1 <= x <= 64 else 2


# Every wrapper entry, so the property samples across all of them.
ENTRIES = [
    "gemv",
    "gemm",
    "threads",
    "map",
    "unmap_bogus",
    "clock",
    "flush",
    "is_tty",
    "term_size",
    "raw_mode",
    "cooked_mode",
    "discard_input",
]


def _drive(data: st.DataObject, tmp: Path, entry: str) -> tuple[list[int], str]:
    """Run one entry with drawn valid/invalid arguments; return (rc values, label)."""
    if entry == "gemv":
        variant = data.draw(st.sampled_from(["valid", "bad_dim", "null"]))
        n = data.draw(st.integers(1, 12))
        k = data.draw(st.integers(1, 12))
        flags = 0
        if variant == "bad_dim":
            bad = data.draw(st.sampled_from([0, -3, TOO_BIG]))
            if data.draw(st.booleans()):
                n = bad
            else:
                k = bad
        elif variant == "null":
            flags = data.draw(st.sampled_from([1, 2, 3]))
        cn, ck = _clamp(n), _clamp(k)
        a = [0.5] * (cn * ck)
        b = [0.5] * ck
        rc = run_blas(tmp, 1, flags, 0, k, n, a, b, cn)
        return [rc], f"gemv {variant} n={n} k={k} flags={flags}"

    if entry == "gemm":
        variant = data.draw(st.sampled_from(["valid", "bad_dim", "null"]))
        m = data.draw(st.integers(1, 6))
        k = data.draw(st.integers(1, 6))
        n = data.draw(st.integers(1, 6))
        flags = 0
        if variant == "bad_dim":
            bad = data.draw(st.sampled_from([0, -3, TOO_BIG]))
            which = data.draw(st.sampled_from(["m", "k", "n"]))
            if which == "m":
                m = bad
            elif which == "k":
                k = bad
            else:
                n = bad
        elif variant == "null":
            flags = data.draw(st.sampled_from([1, 2, 3]))
        cm, ck, cn = _clamp(m), _clamp(k), _clamp(n)
        a = [0.5] * (cm * ck)
        b = [0.5] * (ck * cn)
        rc = run_blas(tmp, 2, flags, m, k, n, a, b, cm * cn)
        return [rc], f"gemm {variant} m={m} k={k} n={n} flags={flags}"

    if entry == "threads":
        rc = run_blas(tmp, 3, 0, 0, 0, 0, [], [], 0)
        return [rc], "threads"

    if entry == "map":
        variant = data.draw(st.sampled_from(["valid", "missing", "empty", "dir"]))
        if variant == "valid":
            content = data.draw(st.binary(min_size=1, max_size=64))
            path = tmp / "map-valid.bin"
            path.write_bytes(content)
        elif variant == "missing":
            path = tmp / "map-does-not-exist.bin"
            if path.exists():
                path.unlink()
        elif variant == "empty":
            path = tmp / "map-empty.bin"
            path.write_bytes(b"")
        else:
            path = tmp
        rc1, rc2, rc3 = run_platform(tmp, 1, str(path).encode("utf-8"))
        return [rc1, rc2, rc3], f"map {variant}"

    if entry == "unmap_bogus":
        rc1, _, _ = run_platform(tmp, 2)
        return [rc1], "unmap_bogus"
    if entry == "clock":
        rc1, rc2, _ = run_platform(tmp, 3)
        return [rc1, rc2], "clock"

    op = {
        "flush": 4,
        "is_tty": 5,
        "term_size": 6,
        "raw_mode": 7,
        "cooked_mode": 8,
        "discard_input": 9,
    }[entry]
    rc1, _, _ = run_platform(tmp, op)
    return [rc1], entry


def property_8_result_code_domain(run: Run, tmp: Path) -> None:
    # Feature: m2-cobol-wrappers, Property 8: Result_Code is always 0 or -1
    # **Validates: Requirements 9.1**
    title = "Property 8: Result_Code is always 0 or -1"
    before = run.failures

    @PBT
    @given(st.data(), st.sampled_from(ENTRIES))
    def result_code_in_domain(data: st.DataObject, entry: str) -> None:
        rcs, label = _drive(data, tmp, entry)
        for rc in rcs:
            assert rc in (0, -1), f"{label}: Result_Code {rc} is not 0 or -1"

    run.property(result_code_in_domain, "Property 8 (every entry): Result_Code domain")
    if run.failures == before:
        print(f"ok {title}", flush=True)


# The invalid-argument cases Property 9 samples across: each one drives a
# wrapper operation with arguments it must reject, so Result_Code is -1 and the
# sentinel-filled outputs stay byte-identical to their value at entry.
INVALID_CASES = [
    "gemv_bad_dim",
    "gemv_null",
    "gemm_bad_dim",
    "gemm_null",
    "map_missing",
    "map_empty",
    "map_dir",
    "unmap_bogus",
    "term_size",
]


def _assert_blas_untouched(out: list[float], label: str) -> None:
    """Every emitted GEMV/GEMM output float must still be the -999.5 sentinel."""
    for i, value in enumerate(out):
        assert value == BLAS_SENTINEL, (
            f"{label}: output[{i}] = {value!r}, changed from sentinel {BLAS_SENTINEL!r}"
        )


def _check_invalid(data: st.DataObject, tmp: Path, case: str) -> None:
    """Drive one invalid case; assert Result_Code -1 and untouched outputs."""
    if case == "gemv_bad_dim":
        n = data.draw(st.integers(1, 12))
        k = data.draw(st.integers(1, 12))
        bad = data.draw(st.sampled_from([0, -3, TOO_BIG]))
        if data.draw(st.booleans()):
            n = bad
        else:
            k = bad
        cn, ck = _clamp(n), _clamp(k)
        rc, out = run_blas_out(tmp, 1, 0, 0, k, n, [0.5] * (cn * ck), [0.5] * ck, cn)
        label = f"gemv bad_dim n={n} k={k}"
        assert rc == -1, f"{label}: expected Result_Code -1, got {rc}"
        _assert_blas_untouched(out, label)
        return

    if case == "gemv_null":
        # Only flag 1 nulls GEMV's W pointer; x and y pass by reference, so
        # their addresses are never null and flags 2/3 would not be rejected.
        n = data.draw(st.integers(1, 12))
        k = data.draw(st.integers(1, 12))
        cn, ck = _clamp(n), _clamp(k)
        rc, out = run_blas_out(tmp, 1, 1, 0, k, n, [0.5] * (cn * ck), [0.5] * ck, cn)
        label = f"gemv null n={n} k={k}"
        assert rc == -1, f"{label}: expected Result_Code -1, got {rc}"
        _assert_blas_untouched(out, label)
        return

    if case == "gemm_bad_dim":
        m = data.draw(st.integers(1, 6))
        k = data.draw(st.integers(1, 6))
        n = data.draw(st.integers(1, 6))
        bad = data.draw(st.sampled_from([0, -3, TOO_BIG]))
        which = data.draw(st.sampled_from(["m", "k", "n"]))
        if which == "m":
            m = bad
        elif which == "k":
            k = bad
        else:
            n = bad
        cm, ck, cn = _clamp(m), _clamp(k), _clamp(n)
        rc, out = run_blas_out(tmp, 2, 0, m, k, n, [0.5] * (cm * ck), [0.5] * (ck * cn), cm * cn)
        label = f"gemm bad_dim m={m} k={k} n={n}"
        assert rc == -1, f"{label}: expected Result_Code -1, got {rc}"
        _assert_blas_untouched(out, label)
        return

    if case == "gemm_null":
        m = data.draw(st.integers(1, 6))
        k = data.draw(st.integers(1, 6))
        n = data.draw(st.integers(1, 6))
        flags = data.draw(st.sampled_from([1, 2, 3]))
        cm, ck, cn = _clamp(m), _clamp(k), _clamp(n)
        rc, out = run_blas_out(
            tmp, 2, flags, m, k, n, [0.5] * (cm * ck), [0.5] * (ck * cn), cm * cn
        )
        label = f"gemm null flags={flags} m={m} k={k} n={n}"
        assert rc == -1, f"{label}: expected Result_Code -1, got {rc}"
        _assert_blas_untouched(out, label)
        return

    if case in ("map_missing", "map_empty", "map_dir"):
        if case == "map_missing":
            path = tmp / "map-does-not-exist.bin"
            if path.exists():
                path.unlink()
        elif case == "map_empty":
            path = tmp / "map-empty.bin"
            path.write_bytes(b"")
        else:
            path = tmp
        decoded = run_platform_out(tmp, 1, str(path).encode("utf-8"))
        label = case.replace("_", " ")
        assert decoded["rc1"] == -1, f"{label}: expected Result_Code -1, got {decoded['rc1']}"
        assert decoded["ptrnull"] == 1, f"{label}: out-pointer not left NULL"
        assert decoded["maplen"] == MAP_LEN_SENTINEL, (
            f"{label}: length = {decoded['maplen']}, changed from sentinel {MAP_LEN_SENTINEL}"
        )
        return

    if case == "unmap_bogus":
        decoded = run_platform_out(tmp, 2)
        assert decoded["rc1"] == -1, f"unmap_bogus: expected Result_Code -1, got {decoded['rc1']}"
        return

    if case == "term_size":
        decoded = run_platform_out(tmp, 6)
        assert decoded["rc1"] == -1, (
            f"term_size: on a non-terminal expected Result_Code -1, got {decoded['rc1']}"
        )
        assert decoded["rows"] == TERM_SENTINEL, (
            f"term_size: rows = {decoded['rows']}, changed from sentinel {TERM_SENTINEL}"
        )
        assert decoded["cols"] == TERM_SENTINEL, (
            f"term_size: cols = {decoded['cols']}, changed from sentinel {TERM_SENTINEL}"
        )
        return

    raise AssertionError(f"unknown invalid case {case!r}")


def property_9_failed_leaves_outputs_unchanged(run: Run, tmp: Path) -> None:
    # Feature: m2-cobol-wrappers, Property 9: A failed operation leaves its outputs unchanged
    # **Validates: Requirements 1.6, 2.5, 4.5, 4.9, 7.2, 9.3**
    title = "Property 9: A failed operation leaves its outputs unchanged"
    before = run.failures

    @PBT
    @given(st.data(), st.sampled_from(INVALID_CASES))
    def failed_leaves_outputs_unchanged(data: st.DataObject, case: str) -> None:
        _check_invalid(data, tmp, case)

    run.property(
        failed_leaves_outputs_unchanged,
        "Property 9 (every entry): a failed op preserves its outputs",
    )
    if run.failures == before:
        print(f"ok {title}", flush=True)


def main() -> None:
    run = Run()
    if build_harnesses(run):
        TMP_ROOT.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="wrapper-contract-", dir=TMP_ROOT) as tmp:
            tmp_path = Path(tmp)
            property_8_result_code_domain(run, tmp_path)
            property_9_failed_leaves_outputs_unchanged(run, tmp_path)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
