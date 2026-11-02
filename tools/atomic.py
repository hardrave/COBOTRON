"""Atomic output, signal cleanup and free space (Requirement 14 criteria 6, 7, 10).

`atomic_output(final)` writes through `.<name>.tmp-<pid>` in the destination
directory and renames it to `final` only after flush and fsync, so the final
name holds either its previous content or the complete new content.
`install_signal_cleanup()` turns SIGINT and SIGTERM into `Interrupted`, an
exception that `finally` blocks and `atomic_output` see like any other; entry
points catch it and exit with `128 + signum` (130 for SIGINT, 143 for SIGTERM).
"""

from __future__ import annotations

import os
import re
import signal
from collections.abc import Iterator
from contextlib import contextmanager
from pathlib import Path
from typing import BinaryIO

FAKE_FREE_ENV = "COBOTRON_FAKE_FREE_BYTES"
EXIT_USAGE = 2
SIGNALS = (signal.SIGINT, signal.SIGTERM)
_DECIMAL = re.compile(r"[0-9]+", re.ASCII)


class Interrupted(BaseException):
    """SIGINT or SIGTERM arrived. A BaseException, so `except Exception` lets it pass."""

    def __init__(self, signum: int) -> None:
        super().__init__(f"signal {signum}")
        self.signum = signum

    @property
    def exit_status(self) -> int:
        return 128 + self.signum


class UsageError(Exception):
    """A bad command-line or environment value; entry points exit with `EXIT_USAGE`."""

    status = EXIT_USAGE


def _raise_interrupted(signum: int, _frame) -> None:
    raise Interrupted(signum)


def install_signal_cleanup() -> None:
    """Make SIGINT and SIGTERM raise `Interrupted(signum)` in the main thread."""
    for signum in SIGNALS:
        signal.signal(signum, _raise_interrupted)


def free_bytes(directory: str | Path) -> int:
    """Free bytes for an unprivileged writer in `directory`'s file system.

    If `COBOTRON_FAKE_FREE_BYTES` is set (only tests set it), its value is
    returned instead; it must be a non-negative decimal integer, otherwise
    `UsageError` is raised.
    """
    fake = os.environ.get(FAKE_FREE_ENV)
    if fake is not None:
        if not _DECIMAL.fullmatch(fake):
            raise UsageError(f"{FAKE_FREE_ENV} must be a decimal integer, got {fake!r}")
        return int(fake)
    stats = os.statvfs(directory)
    return stats.f_bavail * stats.f_frsize


def temp_path(final_path: str | Path, pid: int | None = None) -> Path:
    """The temporary name `atomic_output` uses for `final_path`."""
    final_path = Path(final_path)
    return final_path.with_name(f".{final_path.name}.tmp-{os.getpid() if pid is None else pid}")


def _glob_escape(name: str) -> str:
    """`name` with glob metacharacters made literal."""
    return re.sub(r"([*?\[])", r"[\1]", name)


def _remove_stale(final_path: Path) -> None:
    for stale in final_path.parent.glob(f".{_glob_escape(final_path.name)}.tmp-*"):
        if stale.is_file() or stale.is_symlink():
            stale.unlink(missing_ok=True)


def _fsync_directory(directory: Path) -> None:
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


@contextmanager
def atomic_output(final_path: str | Path) -> Iterator[BinaryIO]:
    """Yield a binary file that replaces `final_path` when the block ends normally.

    1. Removes stale `.<name>.tmp-*` files next to `final_path`.
    2. Creates `.<name>.tmp-<pid>` with `O_CREAT|O_EXCL|O_WRONLY`.
    3. Yields it (seekable, opened `wb`).
    4. On normal exit: flush, fsync, `os.replace` onto `final_path`, fsync of
       the directory.
    5. On any exception, `Interrupted` included: unlinks the temporary file
       and re-raises; `final_path` is untouched.
    """
    final_path = Path(final_path)
    directory = final_path.parent
    _remove_stale(final_path)
    tmp = temp_path(final_path)
    fd = os.open(tmp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
    try:
        with os.fdopen(fd, "wb") as handle:
            fd = -1  # owned by `handle` from here on
            yield handle
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, final_path)
        _fsync_directory(directory)
    except BaseException:
        if fd != -1:
            os.close(fd)
        tmp.unlink(missing_ok=True)
        raise
