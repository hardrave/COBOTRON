"""Downloader for the Checkpoint (Requirement 5).

    env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.download

The pure parts (`read_token`, `redact`, `plan`) do no I/O. The run (`main`,
`fetch_source`) hashes the present Checkpoint files first and decides with
`plan`, so the skip and refuse cases never import `huggingface_hub` and make
no network request. Only a `Download` plan sets `HF_HOME`, `HF_HUB_CACHE` and
the telemetry and hf_transfer variables and then imports the library.

Tests (task 6.6) call `main(models_dir=…, lock_path=…, session_factory=…,
env=…, repo_root=…)` with a temporary models directory, a temporary lock and a
fake session; nothing under the real `models/` is touched then. See `main`.
"""

from __future__ import annotations

import hashlib
import os
import shutil
import signal
import sys
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

from tools.atomic import SIGNALS, Interrupted, install_signal_cleanup
from tools.checkpoint import (
    BLOCK_SIZE,
    CHECKPOINT_DIR,
    CHECKPOINT_FILES,
    LOCK_PATH,
    REPO_ROOT,
    Lock,
    LockError,
    Source,
    load_lock,
    match_sources,
    primary_in_lock,
    sha256_file,
)

NOTE_NOT_IN_LOCK = "not in checkpoint lock"
TOKEN_FILE = ".hf_token"
_MASK_CHARS = "*#?~xX"

MODELS_DIR = REPO_ROOT / "models"
TEMP_PREFIX = ".download-"
CONNECT_TIMEOUT = 10
READ_TIMEOUT = 60

REASON_NO_TOKEN = "no HF token"
REASON_DENIED = "access denied"
REASON_REJECTED = "token rejected"
REASON_NOT_FOUND = "repository, revision or file not found"
REASON_NO_DATA = f"no data for {READ_TIMEOUT} s"
REASON_NETWORK = "network error"


@dataclass(frozen=True)
class Skip:
    """Every Checkpoint file is present and all match one locked source."""


@dataclass(frozen=True)
class Refuse:
    """Present files that the lock does not accept; `lines` are printed as is."""

    lines: tuple[str, ...]


@dataclass(frozen=True)
class Download:
    """Download `missing` (fixed file order), trying `sources_in_order` in turn."""

    missing: tuple[str, ...]
    sources_in_order: tuple[Source, ...]
    notes: tuple[str, ...]


@dataclass(frozen=True)
class LockInvalid:
    """The Checkpoint_Lock itself is invalid; `reason` says why."""

    reason: str


Plan = Skip | Refuse | Download | LockInvalid


def read_token(env: Mapping[str, str], repo_root: str | Path) -> str | None:
    """The HF token: non-blank `HF_TOKEN` first, then non-blank `.hf_token`, else None.

    Both values are stripped; an empty or whitespace-only value counts as none.
    A missing `.hf_token` file counts as none.
    """
    value = (env.get("HF_TOKEN") or "").strip()
    if value:
        return value
    try:
        value = (Path(repo_root) / TOKEN_FILE).read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return None
    return value or None


def _mask(token: str) -> str:
    # The mask must share no character with the token, so that replacing
    # cannot create a new occurrence across a mask boundary.
    for char in _MASK_CHARS:
        if char not in token:
            return char * 3
    code = 0x2588
    while chr(code) in token:
        code += 1
    return chr(code) * 3


def redact(text: str, token: str | None) -> str:
    """`text` with every occurrence of `token` replaced by `***`."""
    if not token:
        return text
    return text.replace(token, _mask(token))


def _refuse_lines(
    offending: list[str], present: dict[str, str], lock: Lock, reason: str
) -> tuple[str, ...]:
    lines = []
    for name in offending:
        lines.append(f"DOWNLOAD: error: {name}: {reason}")
        lines.append(f"DOWNLOAD:   actual   {present[name]}")
        for source in lock.sources:
            lines.append(f"DOWNLOAD:   expected {source.sha256[name]} ({source.repo_id})")
    lines.append("DOWNLOAD: refused: present files do not match the checkpoint lock")
    return tuple(lines)


def plan(present: Mapping[str, str | None], lock: Lock | Mapping) -> Plan:
    """Decide what the run does, from file hashes only. Performs no I/O.

    `present` maps a Checkpoint file name to its SHA-256, or to None (or omits
    it) when the file is absent. `lock` is a `Lock` or a parsed lock object.
    """
    try:
        lock = load_lock(lock) if isinstance(lock, Lock | Mapping) else None
    except LockError as exc:
        return LockInvalid(str(exc))
    if lock is None:
        return LockInvalid("lock must be a Lock or a parsed JSON object")

    hashes = {name: present[name] for name in CHECKPOINT_FILES if present.get(name) is not None}
    missing = tuple(name for name in CHECKPOINT_FILES if name not in hashes)

    unknown = [
        name
        for name, digest in hashes.items()
        if all(source.sha256[name] != digest for source in lock.sources)
    ]
    if unknown:
        return Refuse(_refuse_lines(unknown, hashes, lock, "matches no locked source"))

    common = match_sources(hashes, lock)
    if not common:
        split = [
            name
            for name, digest in hashes.items()
            if not all(source.sha256[name] == digest for source in lock.sources)
        ]
        return Refuse(_refuse_lines(split, hashes, lock, "present files match no single source"))

    if not missing:
        return Skip()
    sources = tuple(source for source in lock.sources if source.repo_id in common)
    notes = () if primary_in_lock(lock) else (NOTE_NOT_IN_LOCK,)
    return Download(missing=missing, sources_in_order=sources, notes=notes)


# ---------------------------------------------------------------------------
# The run.


class SourceError(Exception):
    """One source failed in a way that allows falling back; `reason` says how."""

    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


class HashMismatch(Exception):
    """A downloaded file's SHA-256 differs from the lock; no fallback (criterion 10)."""

    def __init__(self, name: str, expected: str, actual: str) -> None:
        super().__init__(f"{name} expected {expected} actual {actual}")
        self.name = name
        self.expected = expected
        self.actual = actual


def _say(line: str, token: str | None) -> None:
    print(redact(line, token), flush=True)


def _classify(exc: BaseException, token_sent: bool) -> str | None:
    """The fallback reason for a library or network error, or None if it is neither."""
    import requests
    from huggingface_hub.errors import (
        GatedRepoError,
        HfHubHTTPError,
        RepositoryNotFoundError,
    )
    from urllib3.exceptions import ReadTimeoutError

    if isinstance(exc, HfHubHTTPError):
        status = getattr(exc.response, "status_code", None)
        # The Hub answers an unknown token on a gated repository with 401 and
        # error code GatedRepo, a valid token without access with 403 GatedRepo.
        if status == 401 and token_sent:
            return REASON_REJECTED
        if isinstance(exc, GatedRepoError):
            return REASON_DENIED
        if isinstance(exc, RepositoryNotFoundError) or status in (401, 404):
            return REASON_NOT_FOUND
        if status == 403:
            return REASON_DENIED
        return f"HTTP {status}"
    if isinstance(exc, requests.exceptions.ReadTimeout):
        return REASON_NO_DATA
    # requests reports a read timeout during `iter_content` as a ConnectionError
    # wrapping urllib3's ReadTimeoutError.
    if isinstance(exc, requests.exceptions.ConnectionError) and any(
        isinstance(arg, ReadTimeoutError) for arg in exc.args
    ):
        return REASON_NO_DATA
    if isinstance(exc, requests.exceptions.RequestException):
        # requests wraps urllib3's MaxRetryError, whose `reason` names the cause
        # (NameResolutionError, NewConnectionError, ConnectTimeoutError, ...).
        causes = [getattr(arg, "reason", None) for arg in exc.args]
        cause = next((c for c in causes if isinstance(c, BaseException)), None)
        host = urlsplit(getattr(exc.request, "url", None) or "").hostname
        where = f" ({host})" if host else ""
        detail = type(cause).__name__ if cause is not None else type(exc).__name__
        return f"{REASON_NETWORK}{where}: {detail}"
    return None


def fetch_source(
    source: Source,
    files: tuple[str, ...],
    tmpdir: Path,
    token: str | None,
    session,
) -> None:
    """Download `files` of `source` at its locked revision into `tmpdir`, verified.

    `token` is sent only when it is not None (the caller passes None for the
    mirror, so a rejected token cannot break the public mirror). `session` is
    anything with `get(url, stream=, timeout=, headers=)` returning a
    `requests.Response`-like object (`status_code`, `raise_for_status`,
    `iter_content`, `close`); tests pass a fake one.

    Raises `SourceError(reason)` for the failures that allow a fallback and
    `HashMismatch` when a file arrives complete but with the wrong SHA-256; the
    bad file is deleted before raising. Other exceptions propagate.
    """
    from huggingface_hub import hf_hub_url
    from huggingface_hub.utils import build_hf_headers, hf_raise_for_status

    headers = build_hf_headers(token=token if token is not None else False)
    tmpdir.mkdir(parents=True, exist_ok=True)
    for name in files:
        url = hf_hub_url(source.repo_id, name, revision=source.revision)
        target = tmpdir / name
        digest = hashlib.sha256()
        size = 0
        _say(f"DOWNLOAD: {source.repo_id}: fetching {name}", token)
        try:
            response = session.get(
                url, stream=True, timeout=(CONNECT_TIMEOUT, READ_TIMEOUT), headers=headers
            )
            try:
                hf_raise_for_status(response)
                with open(target, "xb") as handle:
                    for chunk in response.iter_content(chunk_size=BLOCK_SIZE):
                        if chunk:
                            handle.write(chunk)
                            digest.update(chunk)
                            size += len(chunk)
            finally:
                response.close()
        except Exception as exc:
            reason = _classify(exc, token is not None)
            if reason is None:
                raise
            raise SourceError(reason) from None
        actual = digest.hexdigest()
        expected = source.sha256[name]
        if actual != expected:
            target.unlink(missing_ok=True)
            raise HashMismatch(name, expected, actual)
        _say(f"DOWNLOAD: {source.repo_id}: {name} verified ({size} bytes)", token)


def _remove_leftovers(models_dir: Path) -> None:
    for path in sorted(models_dir.glob(f"{TEMP_PREFIX}*")):
        if path.is_dir() and not path.is_symlink():
            shutil.rmtree(path)
        else:
            path.unlink()


def _present_hashes(checkpoint_dir: Path) -> dict[str, str | None]:
    return {
        name: sha256_file(checkpoint_dir / name) if (checkpoint_dir / name).is_file() else None
        for name in CHECKPOINT_FILES
    }


_HF_ENV = ("HF_HOME", "HF_HUB_CACHE", "HF_HUB_DISABLE_TELEMETRY", "HF_HUB_ENABLE_HF_TRANSFER")


def _hf_environment(workdir: Path) -> dict[str, str]:
    return {
        "HF_HOME": str(workdir / "hf-home"),
        "HF_HUB_CACHE": str(workdir / "hf-cache"),
        "HF_HUB_DISABLE_TELEMETRY": "1",
        "HF_HUB_ENABLE_HF_TRANSFER": "0",
    }


def _default_session():
    from huggingface_hub.utils import get_session

    return get_session()


def _run_download(
    chosen: Download,
    checkpoint_dir: Path,
    workdir: Path,
    token: str | None,
    session_factory: Callable[[], object] | None,
) -> int:
    if NOTE_NOT_IN_LOCK in chosen.notes:
        _say(f"DOWNLOAD: primary source unavailable: {NOTE_NOT_IN_LOCK}", token)
    session = (session_factory or _default_session)()
    failures: list[tuple[str, str]] = []
    sources = chosen.sources_in_order
    for index, source in enumerate(sources):
        has_next = index + 1 < len(sources)
        sent = token if source.role == "primary" else None
        subdir = workdir / str(index)
        try:
            if source.role == "primary" and token is None:
                raise SourceError(REASON_NO_TOKEN)
            fetch_source(source, chosen.missing, subdir, sent, session)
        except SourceError as exc:
            failures.append((source.repo_id, exc.reason))
            if source.role == "primary" and has_next:
                _say(f"DOWNLOAD: primary source unavailable: {exc.reason}", token)
            shutil.rmtree(subdir, ignore_errors=True)
            continue
        except HashMismatch as exc:
            _say(f"DOWNLOAD: error: {exc}", token)
            return 1
        checkpoint_dir.mkdir(parents=True, exist_ok=True)
        for name in chosen.missing:
            os.replace(subdir / name, checkpoint_dir / name)
        _say(f"DOWNLOAD: done (source: {source.repo_id})", token)
        return 0
    for repo_id, reason in failures:
        _say(f"DOWNLOAD: error: {repo_id}: {reason}", token)
    return 1


def _run(
    models_dir: Path,
    lock_path: Path,
    token: str | None,
    session_factory: Callable[[], object] | None,
) -> int:
    checkpoint_dir = models_dir / CHECKPOINT_DIR.name
    if models_dir.is_dir():
        _remove_leftovers(models_dir)
    try:
        lock = load_lock(lock_path)
    except LockError as exc:
        _say(f"DOWNLOAD: error: checkpoint lock: {exc}", token)
        return 1
    chosen = plan(_present_hashes(checkpoint_dir), lock)
    if isinstance(chosen, LockInvalid):
        _say(f"DOWNLOAD: error: checkpoint lock: {chosen.reason}", token)
        return 1
    if isinstance(chosen, Refuse):
        for line in chosen.lines:
            _say(line, token)
        return 1
    if isinstance(chosen, Skip):
        _say("DOWNLOAD: checkpoint present, skipped", token)
        return 0

    workdir = models_dir / f"{TEMP_PREFIX}{os.getpid()}"
    saved = {name: os.environ.get(name) for name in (*_HF_ENV, "HF_TOKEN")}
    try:
        workdir.mkdir(parents=True)
        os.environ.update(_hf_environment(workdir))
        os.environ.pop("HF_TOKEN", None)  # the token reaches the library only as an argument
        return _run_download(chosen, checkpoint_dir, workdir, token, session_factory)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
        for name, value in saved.items():
            if value is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = value


def main(
    *,
    models_dir: str | Path | None = None,
    lock_path: str | Path | None = None,
    session_factory: Callable[[], object] | None = None,
    env: Mapping[str, str] | None = None,
    repo_root: str | Path | None = None,
) -> int:
    """Run the Downloader; returns the exit status. Every line goes through `redact`.

    Injection points for tests (all default to the real thing):
    - `models_dir`: the directory holding `Llama-3.2-1B-Instruct/` and the
      `.download-<pid>/` temporary directories (default `models/`).
    - `lock_path`: the Checkpoint_Lock (default `checkpoint-lock.json`).
    - `session_factory`: zero-argument callable returning the HTTP session
      used by `fetch_source` (default `huggingface_hub.utils.get_session`).
    - `env` and `repo_root`: where `read_token` looks for `HF_TOKEN` and
      `.hf_token` (default `os.environ` and the repository root).

    The HF variables in `os.environ` are set only for a download and restored
    afterwards; `HF_TOKEN` is removed from `os.environ` during the download.
    SIGINT and SIGTERM raise `tools.atomic.Interrupted` (through
    `install_signal_cleanup`), so the temporary directory is deleted in
    `finally`; the run then returns 128 + signal number. Previous handlers are
    restored on return, so tests can call `main` repeatedly in one process.
    """
    models_dir = Path(models_dir) if models_dir is not None else MODELS_DIR
    lock_path = Path(lock_path) if lock_path is not None else LOCK_PATH
    token: str | None = None
    previous = {signum: signal.getsignal(signum) for signum in SIGNALS}
    install_signal_cleanup()
    try:
        token = read_token(
            os.environ if env is None else env,
            REPO_ROOT if repo_root is None else repo_root,
        )
        return _run(models_dir, lock_path, token, session_factory)
    except Interrupted as exc:
        _say(f"DOWNLOAD: interrupted by signal {exc.signum}", token)
        return exc.exit_status
    except Exception as exc:  # one line, no traceback
        _say(f"DOWNLOAD: error: {type(exc).__name__}: {exc}", token)
        return 1
    finally:
        for signum, handler in previous.items():
            if handler is not None:  # None: installed outside Python, cannot be restored
                signal.signal(signum, handler)


if __name__ == "__main__":
    sys.exit(main())
