"""The Checkpoint (the six downloaded Hugging Face files) and its Checkpoint_Lock.

`checkpoint-lock.json` lives at the repository root and lists, per accepted
source, the repository revision and the SHA-256 of each Checkpoint file. It
always has the mirror entry; the primary entry exists only if the lock was
created with an HF token that can read the gated repository. See Requirement 5
and the "Checkpoint and Checkpoint_Lock" section of the M1 design.
"""

from __future__ import annotations

import hashlib
import json
import re
from collections.abc import Mapping
from dataclasses import dataclass
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
CHECKPOINT_DIR = Path("models/Llama-3.2-1B-Instruct")
CHECKPOINT_FILES = (
    "config.json",
    "generation_config.json",
    "model.safetensors",
    "tokenizer.json",
    "tokenizer_config.json",
    "special_tokens_map.json",
)
LOCK_PATH = REPO_ROOT / "checkpoint-lock.json"

PRIMARY_REPO = "meta-llama/Llama-3.2-1B-Instruct"
MIRROR_REPO = "unsloth/Llama-3.2-1B-Instruct"
ROLE_REPOS = {"primary": PRIMARY_REPO, "mirror": MIRROR_REPO}

BLOCK_SIZE = 8 * 1024 * 1024
_SHA256 = re.compile(r"^[0-9a-f]{64}$")
_REVISION = re.compile(r"^[0-9a-f]{40}$")


class LockError(ValueError):
    """The Checkpoint_Lock is missing, unreadable or malformed."""


@dataclass(frozen=True)
class Source:
    """One locked source: repository id, role, revision and per-file SHA-256."""

    repo_id: str
    role: str
    revision: str
    sha256: Mapping[str, str]


@dataclass(frozen=True)
class Lock:
    """A validated Checkpoint_Lock; `sources` is in lock order (primary first)."""

    files: tuple[str, ...]
    sources: tuple[Source, ...]


def sha256_file(path: str | Path) -> str:
    """Lowercase hex SHA-256 of a file, read in 8 MiB blocks."""
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        while block := handle.read(BLOCK_SIZE):
            digest.update(block)
    return digest.hexdigest()


def _parse_source(index: int, raw: object) -> Source:
    where = f"sources[{index}]"
    if not isinstance(raw, Mapping):
        raise LockError(f"{where} is not an object")
    role = raw.get("role")
    if role not in ROLE_REPOS:
        raise LockError(f"{where}.role is {role!r}, expected 'primary' or 'mirror'")
    repo_id = raw.get("repo_id")
    if repo_id != ROLE_REPOS[role]:
        raise LockError(f"{where}.repo_id is {repo_id!r}, expected {ROLE_REPOS[role]!r}")
    revision = raw.get("revision")
    if not isinstance(revision, str) or not _REVISION.match(revision):
        raise LockError(f"{where}.revision is {revision!r}, expected 40 lowercase hex digits")
    hashes = raw.get("sha256")
    if not isinstance(hashes, Mapping):
        raise LockError(f"{where}.sha256 is not an object")
    if set(hashes) != set(CHECKPOINT_FILES):
        missing = sorted(set(CHECKPOINT_FILES) - set(hashes))
        extra = sorted(set(hashes) - set(CHECKPOINT_FILES))
        raise LockError(f"{where}.sha256 file names wrong: missing {missing}, unexpected {extra}")
    for name in CHECKPOINT_FILES:
        value = hashes[name]
        if not isinstance(value, str) or not _SHA256.match(value):
            raise LockError(
                f"{where}.sha256[{name!r}] is {value!r}, expected 64 lowercase hex digits"
            )
    return Source(
        repo_id=repo_id,
        role=role,
        revision=revision,
        sha256={name: hashes[name] for name in CHECKPOINT_FILES},
    )


def load_lock(source: str | Path | Mapping | Lock | None = None) -> Lock:
    """Load and validate a Checkpoint_Lock.

    `source` is a path (default `checkpoint-lock.json` at the repository root),
    an already parsed JSON object, or a `Lock` (returned unchanged). The lock
    must list the six Checkpoint files in their fixed order, have exactly one
    mirror entry, at most one primary entry, the primary before the mirror, and
    the six file names in every entry. Raises `LockError` otherwise.
    """
    if isinstance(source, Lock):
        return source
    if source is None or isinstance(source, str | Path):
        path = Path(source) if source is not None else LOCK_PATH
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except OSError as exc:
            raise LockError(f"cannot read {path}: {exc.strerror or exc}") from None
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            raise LockError(f"{path} is not valid JSON: {exc}") from None
    else:
        data = source
    if not isinstance(data, Mapping):
        raise LockError("lock is not a JSON object")
    files = data.get("files")
    if not isinstance(files, list | tuple) or tuple(files) != CHECKPOINT_FILES:
        raise LockError(f"files is {files!r}, expected {list(CHECKPOINT_FILES)!r}")
    raw_sources = data.get("sources")
    if not isinstance(raw_sources, list | tuple) or not raw_sources:
        raise LockError("sources is not a non-empty list")
    sources = tuple(_parse_source(i, raw) for i, raw in enumerate(raw_sources))
    roles = [s.role for s in sources]
    if roles.count("mirror") != 1:
        raise LockError(f"expected exactly one mirror entry, found {roles.count('mirror')}")
    if roles.count("primary") > 1:
        raise LockError(f"expected at most one primary entry, found {roles.count('primary')}")
    if roles not in (["mirror"], ["primary", "mirror"]):
        raise LockError(f"entries in wrong order: {roles}, primary must come before mirror")
    return Lock(files=CHECKPOINT_FILES, sources=sources)


def match_sources(hashes: Mapping[str, str | None], lock: Lock) -> list[str]:
    """Repository ids, in lock order, whose entries match every present file.

    `hashes` maps a Checkpoint file name to its SHA-256, or to None (or omits
    it) when the file is absent. With no file present every source matches.
    """
    present = {name: hashes.get(name) for name in CHECKPOINT_FILES}
    return [
        source.repo_id
        for source in lock.sources
        if all(h is None or source.sha256[name] == h for name, h in present.items())
    ]


def primary_in_lock(lock: Lock) -> bool:
    """True when the lock has a primary entry."""
    return any(source.role == "primary" for source in lock.sources)
