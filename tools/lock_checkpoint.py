"""Create `checkpoint-lock.json` from the local Checkpoint (Requirement 5 criterion 12).

Run once, with network access:

    env PYTHONPATH=. PYTHONPYCACHEPREFIX=build/pycache .venv/bin/python -m tools.lock_checkpoint

The mirror (`unsloth/Llama-3.2-1B-Instruct`) is always locked. The primary
(`meta-llama/Llama-3.2-1B-Instruct`) is locked only when an HF token is found
and can read the gated repository. For each locked source the tool walks the
commits newest first and picks the newest one whose six file hashes equal the
local Checkpoint's: LFS files from their `lfs.sha256` metadata, small files by
downloading them into a temporary directory and hashing them. If no commit
matches, the newest commit is locked and the non-match is reported.

The token is passed only to `huggingface_hub` and every printed line goes
through `download.redact`. `HF_HOME` and `HF_HUB_CACHE` point into a temporary
directory that is deleted at the end, so nothing is cached elsewhere.
"""

from __future__ import annotations

import json
import os
import shutil
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

from tools.checkpoint import (
    CHECKPOINT_DIR,
    CHECKPOINT_FILES,
    LOCK_PATH,
    MIRROR_REPO,
    PRIMARY_REPO,
    REPO_ROOT,
    load_lock,
    sha256_file,
)
from tools.download import read_token, redact

REASON_NO_TOKEN = "no HF token"
REASON_DENIED = "access denied"
REASON_REJECTED = "token rejected"


class LockToolError(Exception):
    """A failure that stops the run; the message is printed as `LOCK: error: …`."""


@dataclass(frozen=True)
class Locked:
    """The commit chosen for one source and whether it matches the local files."""

    repo_id: str
    role: str
    revision: str
    sha256: dict[str, str]
    matches: bool


def _say(line: str, token: str | None) -> None:
    print(redact(line, token), flush=True)


def local_hashes(checkpoint_dir: Path) -> dict[str, str]:
    """SHA-256 of each of the six local Checkpoint files; all must exist."""
    missing = [name for name in CHECKPOINT_FILES if not (checkpoint_dir / name).is_file()]
    if missing:
        raise LockToolError(f"local checkpoint incomplete, missing: {', '.join(missing)}")
    return {name: sha256_file(checkpoint_dir / name) for name in CHECKPOINT_FILES}


def primary_access(hub, token: str | None, cache_dir: Path) -> str | None:
    """None when the token can read the primary repository, else the reason.

    `model_info` alone succeeds on a gated repository without access, so the
    check also downloads `config.json`, which a gated repository refuses.
    """
    if token is None:
        return REASON_NO_TOKEN
    from huggingface_hub.errors import GatedRepoError, HfHubHTTPError, RepositoryNotFoundError

    try:
        hub.HfApi().model_info(PRIMARY_REPO, token=token)
        hub.hf_hub_download(PRIMARY_REPO, "config.json", cache_dir=str(cache_dir), token=token)
    except GatedRepoError:
        return REASON_DENIED
    except RepositoryNotFoundError:
        return REASON_REJECTED
    except HfHubHTTPError as exc:
        status = getattr(exc.response, "status_code", None)
        if status == 401:
            return REASON_REJECTED
        if status == 403:
            return REASON_DENIED
        raise
    return None


def commit_hashes(
    hub, repo_id: str, revision: str, token: str | bool, cache_dir: Path, blob_cache: dict
) -> dict[str, str] | None:
    """The six SHA-256 values at `revision`, or None if a file is absent there.

    `blob_cache` maps a git blob id to its SHA-256 so that a small file that is
    unchanged across commits is downloaded only once.
    """
    info = hub.HfApi().model_info(repo_id, revision=revision, files_metadata=True, token=token)
    siblings = {s.rfilename: s for s in info.siblings or ()}
    if any(name not in siblings for name in CHECKPOINT_FILES):
        return None
    hashes = {}
    for name in CHECKPOINT_FILES:
        sibling = siblings[name]
        if sibling.lfs is not None:
            hashes[name] = sibling.lfs.sha256
            continue
        if name == "model.safetensors":
            raise LockToolError(f"{repo_id}@{revision}: model.safetensors is not an LFS file")
        key = sibling.blob_id
        if key not in blob_cache:
            path = hub.hf_hub_download(
                repo_id, name, revision=revision, cache_dir=str(cache_dir), token=token
            )
            blob_cache[key] = sha256_file(path)
        hashes[name] = blob_cache[key]
    return hashes


def lock_source(
    hub,
    repo_id: str,
    role: str,
    local: dict[str, str],
    token: str | bool,
    cache_dir: Path,
    say,
) -> Locked:
    """Pick the newest commit of `repo_id` matching `local`, else the newest commit."""
    commits = hub.HfApi().list_repo_commits(repo_id, token=token)
    if not commits:
        raise LockToolError(f"{repo_id}: no commits listed")
    blob_cache: dict[str, str] = {}
    newest: tuple[str, dict[str, str]] | None = None
    for commit in commits:
        hashes = commit_hashes(hub, repo_id, commit.commit_id, token, cache_dir, blob_cache)
        if hashes is None:
            continue
        if newest is None:
            newest = (commit.commit_id, hashes)
        if hashes == local:
            say(f"LOCK: {repo_id}: revision {commit.commit_id} matches the local checkpoint")
            return Locked(repo_id, role, commit.commit_id, hashes, True)
    if newest is None:
        raise LockToolError(f"{repo_id}: no commit has all six checkpoint files")
    revision, hashes = newest
    differ = [name for name in CHECKPOINT_FILES if hashes[name] != local[name]]
    say(
        f"LOCK: {repo_id}: no commit matches the local checkpoint;"
        f" locked newest revision {revision} (differs in {', '.join(differ)})"
    )
    return Locked(repo_id, role, revision, hashes, False)


def lock_document(sources: list[Locked]) -> dict:
    """The Checkpoint_Lock JSON object, primary first, then mirror."""
    return {
        "files": list(CHECKPOINT_FILES),
        "sources": [
            {
                "repo_id": s.repo_id,
                "role": s.role,
                "revision": s.revision,
                "sha256": {name: s.sha256[name] for name in CHECKPOINT_FILES},
            }
            for s in sources
        ],
    }


def write_lock(document: dict, path: Path) -> None:
    """Validate `document`, then write it to `path` through a temporary file."""
    load_lock(document)
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}")
    try:
        with open(tmp, "w", encoding="utf-8") as handle:
            json.dump(document, handle, indent=2)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)
    load_lock(path)


def run(token: str | None, workdir: Path) -> int:
    os.environ["HF_HOME"] = str(workdir / "hf-home")
    os.environ["HF_HUB_CACHE"] = str(workdir / "hf-cache")
    os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"
    os.environ["HF_HUB_ENABLE_HF_TRANSFER"] = "0"
    os.environ["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
    os.environ.pop("HF_TOKEN", None)  # the token reaches the library only as an argument
    import huggingface_hub as hub

    def say(line: str) -> None:
        _say(line, token)

    local = local_hashes(REPO_ROOT / CHECKPOINT_DIR)
    say(f"LOCK: hashed local checkpoint in {CHECKPOINT_DIR}")
    cache_dir = workdir / "files"

    sources: list[Locked] = []
    reason = primary_access(hub, token, cache_dir)
    if reason is None:
        sources.append(lock_source(hub, PRIMARY_REPO, "primary", local, token, cache_dir, say))
    else:
        say(f"LOCK: primary not locked: {reason}")
    sources.append(lock_source(hub, MIRROR_REPO, "mirror", local, False, cache_dir, say))

    write_lock(lock_document(sources), LOCK_PATH)
    count = f"{len(sources)} source" + ("s" if len(sources) > 1 else "")
    say(f"LOCK: wrote {LOCK_PATH.relative_to(REPO_ROOT)} ({count})")
    matching = [s.repo_id for s in sources if s.matches]
    if not matching:
        say("LOCK: local checkpoint matches no locked source")
        return 1
    say(f"LOCK: local checkpoint matches {' '.join(matching)}")
    return 0


def main() -> int:
    token = read_token(os.environ, REPO_ROOT)
    workdir = Path(tempfile.mkdtemp(prefix="cobotron-lock-"))
    try:
        return run(token, workdir)
    except LockToolError as exc:
        _say(f"LOCK: error: {exc}", token)
        return 1
    except Exception as exc:  # network and library errors: one line, no traceback
        _say(f"LOCK: error: {type(exc).__name__}: {exc}", token)
        return 1
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
