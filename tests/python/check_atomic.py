"""Atomic output on small files (Property 7, small-file part; Requirements 14.6, 14.10, 11.10).

Drives `tools.atomic.atomic_output` in temporary directories only. Failures
are injected by raising inside the `with` block after k bytes, or by wrapping
`os.fsync` / `os.replace` for the duration of one call. Also covers stale
temporary files, `Interrupted` from a real SIGTERM and the
`COBOTRON_FAKE_FREE_BYTES` parsing in `free_bytes`.

The last line is `CHECK-ATOMIC: ok` (the convert interruption test requires
it), so this driver ends with its own `finish` instead of `Run.finish`.
"""

from __future__ import annotations

import os
import signal
import sys
import tempfile
from collections.abc import Callable
from contextlib import contextmanager
from pathlib import Path
from typing import NoReturn
from unittest import mock

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.atomic import (
    EXIT_USAGE,
    FAKE_FREE_ENV,
    Interrupted,
    UsageError,
    atomic_output,
    free_bytes,
    install_signal_cleanup,
    temp_path,
)

# Failure points: none; an exception inside the block after k bytes (before
# fsync); os.fsync raising on the temporary file; os.fsync succeeding and an
# exception right after it; os.replace raising (after fsync).
MODES = ("none", "in-block", "fsync-raises", "after-fsync", "replace-raises")
# `.tmp-` names of other names in the same directory, which must survive.
BYSTANDERS = (".other.bin.tmp-1", "other.bin", ".x.tmp-2")
# Final names, including glob metacharacters that the stale-file glob must escape.
NAMES = st.sampled_from(["weights.bin", "tokenizer.bin", "w[1].bin", "a*b?.json", "t.tmp"])
CONTENT = st.binary(max_size=4096)


class Injected(Exception):
    """The failure the test injects."""


def _fail_on_call(real: Callable, n: int, *, after: bool) -> Callable:
    """`real` wrapped to raise `Injected` on its n-th call (after running it if `after`)."""
    calls = [0]

    def wrapper(*args, **kwargs):
        calls[0] += 1
        if calls[0] == n:
            if after:
                real(*args, **kwargs)
            raise Injected(f"{real.__name__} call {n}")
        return real(*args, **kwargs)

    return wrapper


@contextmanager
def _inject(mode: str):
    if mode == "fsync-raises":
        with mock.patch.object(os, "fsync", _fail_on_call(os.fsync, 1, after=False)):
            yield
    elif mode == "after-fsync":
        with mock.patch.object(os, "fsync", _fail_on_call(os.fsync, 1, after=True)):
            yield
    elif mode == "replace-raises":
        with mock.patch.object(os, "replace", _fail_on_call(os.replace, 1, after=False)):
            yield
    else:
        yield


def _listing(directory: Path) -> dict[str, bytes]:
    return {p.name: p.read_bytes() for p in directory.iterdir()}


def _chunks(data: bytes, sizes: list[int]) -> list[bytes]:
    out, pos = [], 0
    for size in sizes:
        if pos >= len(data):
            break
        out.append(data[pos : pos + size])
        pos += size
    if pos < len(data):
        out.append(data[pos:])
    return out


# Feature: m1-toolchain-conversion, Property 7: Atomic output never leaves a partial file
# **Validates: Requirements 14.6, 14.10, 11.10**
@PBT
@given(
    name=NAMES,
    existing=st.none() | CONTENT,
    data=CONTENT,
    chunk_sizes=st.lists(st.integers(1, 1024), max_size=8),
    mode=st.sampled_from(MODES),
    k_fraction=st.floats(0.0, 1.0),
    interrupt=st.booleans(),
    stale_pids=st.lists(st.integers(1, 4_000_000), max_size=3, unique=True),
)
def prop_atomic_output(name, existing, data, chunk_sizes, mode, k_fraction, interrupt, stale_pids):
    with tempfile.TemporaryDirectory(prefix="check-atomic-") as tmp:
        directory = Path(tmp)
        final = directory / name
        for bystander in BYSTANDERS:
            (directory / bystander).write_bytes(b"bystander " + bystander.encode())
        if existing is not None:
            final.write_bytes(existing)
        for pid in stale_pids:
            temp_path(final, pid).write_bytes(b"stale")
        before = {
            n: b for n, b in _listing(directory).items() if ".tmp-" not in n or n in BYSTANDERS
        }
        assert len(before) == len(BYSTANDERS) + (existing is not None)

        k = int(k_fraction * len(data))
        error = Interrupted(signal.SIGTERM) if interrupt else Injected("in block")
        raised: BaseException | None = None
        try:
            with _inject(mode), atomic_output(final) as handle:
                assert handle.seekable()
                tmp_file = temp_path(final)
                assert tmp_file.parent == directory and tmp_file.name != final.name
                assert tmp_file.exists()
                stale_left = [temp_path(final, p) for p in stale_pids if p != os.getpid()]
                assert not any(p.exists() for p in stale_left), "stale temp file not removed"
                written = data[:k] if mode == "in-block" else data
                for chunk in _chunks(written, chunk_sizes):
                    handle.write(chunk)
                # Until the block ends, the final name keeps its old state (14.6).
                assert (final.read_bytes() if final.exists() else None) == existing
                if mode == "in-block":
                    raise error
        except (Injected, Interrupted) as exc:
            raised = exc

        after = _listing(directory)
        if mode == "none":
            assert raised is None, f"unexpected {raised!r}"
            assert after == {**before, name: data}, f"after success: {sorted(after)}"
        else:
            expected_error = error if mode == "in-block" else None
            assert raised is not None, "the injected failure did not propagate"
            if expected_error is not None:
                assert raised is expected_error, f"re-raised {raised!r}, not {expected_error!r}"
            assert after == before, f"after failure in {mode}: {sorted(after)} vs {sorted(before)}"


def check_seek_rewrite(run: Run) -> None:
    """The yielded file is seekable: a header patched after the payload lands in the final file."""
    with tempfile.TemporaryDirectory(prefix="check-atomic-") as tmp:
        final = Path(tmp) / "out.bin"
        with atomic_output(final) as handle:
            handle.write(b"\0" * 8 + b"payload")
            handle.seek(0)
            handle.write(b"HEADER!!")
        run.check(final.read_bytes() == b"HEADER!!payload", "seek and rewrite inside atomic_output")
        run.check(sorted(os.listdir(tmp)) == ["out.bin"], "only the final file after success")


def check_real_sigterm(run: Run) -> None:
    """A real SIGTERM mid-write becomes `Interrupted` (exit status 143) and leaves no trace."""
    saved = {s: signal.getsignal(s) for s in (signal.SIGINT, signal.SIGTERM)}
    try:
        install_signal_cleanup()
        with tempfile.TemporaryDirectory(prefix="check-atomic-") as tmp:
            final = Path(tmp) / "weights.bin"
            final.write_bytes(b"old content")
            caught: Interrupted | None = None
            try:
                with atomic_output(final) as handle:
                    handle.write(b"partial new content")
                    os.kill(os.getpid(), signal.SIGTERM)
                    handle.write(b"never reached")
            except Interrupted as exc:
                caught = exc
            run.check(
                caught is not None and caught.signum == signal.SIGTERM, "SIGTERM raised Interrupted"
            )
            run.check(
                caught is not None and caught.exit_status == 143, "SIGTERM exit status is 143"
            )
            run.check(final.read_bytes() == b"old content", "SIGTERM left the final file unchanged")
            run.check(sorted(os.listdir(tmp)) == ["weights.bin"], "SIGTERM left no temporary file")
            run.check(Interrupted(signal.SIGINT).exit_status == 130, "SIGINT exit status is 130")
            run.check(
                not isinstance(Interrupted(15), Exception), "Interrupted passes `except Exception`"
            )
    finally:
        for signum, handler in saved.items():
            signal.signal(signum, handler)


def check_free_bytes(run: Run) -> None:
    """`COBOTRON_FAKE_FREE_BYTES` is used when decimal, else a usage error (status 2)."""
    with tempfile.TemporaryDirectory(prefix="check-atomic-") as tmp:
        with mock.patch.dict(os.environ):
            os.environ.pop(FAKE_FREE_ENV, None)
            stats = os.statvfs(tmp)
            real = free_bytes(tmp)
            # Other processes may write between the two statvfs calls, so only bound it.
            run.check(
                isinstance(real, int) and 0 <= real <= stats.f_blocks * stats.f_frsize,
                f"free_bytes without the fake value is a statvfs byte count (got {real})",
            )
            for value, expected in (("0", 0), ("123", 123), ("007", 7), ("4932501504", 4932501504)):
                os.environ[FAKE_FREE_ENV] = value
                got = free_bytes(tmp)
                run.check(
                    got == expected, f"{FAKE_FREE_ENV}={value!r} gives {expected} (got {got})"
                )
            for value in (
                "",
                "-1",
                "+5",
                " 12",
                "12 ",
                "12\n",
                "1e3",
                "0x10",
                "1.5",
                "abc",
                "\u0661\u0662",
            ):
                os.environ[FAKE_FREE_ENV] = value
                try:
                    got = free_bytes(tmp)
                except UsageError as exc:
                    run.check(
                        exc.status == EXIT_USAGE == 2, f"{FAKE_FREE_ENV}={value!r} usage status 2"
                    )
                else:
                    run.check(False, f"{FAKE_FREE_ENV}={value!r} accepted as {got}")


def finish(run: Run, name: str) -> NoReturn:
    sys.stdout.flush()
    if run.failures == 0:
        print(f"{name}: ok", flush=True)
        sys.exit(0)
    print(f"{name}: FAILED ({run.failures} failed checks)", flush=True)
    sys.exit(1)


def main() -> NoReturn:
    run = Run()
    run.property(prop_atomic_output, "Property 7: atomic output never leaves a partial file")
    check_seek_rewrite(run)
    check_real_sigterm(run)
    check_free_bytes(run)
    finish(run, driver_name(__file__))


if __name__ == "__main__":
    main()
