"""Check that .venv holds exactly the packages pinned in requirements.lock.

Run as `.venv/bin/python -m tools.venv_check` (that is what `make venv-check`
does). Uses the standard library only, apart from importing torch for the
CUDA build check. See Requirement 3 and the "Python environment" section of
the M1 design.
"""

from __future__ import annotations

import importlib.metadata
import re
import sys
from dataclasses import dataclass
from pathlib import Path

LOCK_PATH = Path(__file__).resolve().parent.parent / "requirements.lock"
REPORTED = ("torch", "transformers", "tokenizers", "safetensors", "numpy", "ruff")
IGNORED = frozenset({"pip"})
TORCH_LOCAL_LABEL = "+cpu"
_LOCK_LINE = re.compile(r"^([A-Za-z0-9._-]+)==([^=\s]+)$")


@dataclass(frozen=True, order=True)
class Mismatch:
    """One difference between the lock and the venv.

    `pinned` is None when the package is not in the lock ("not pinned");
    `installed` is None when it is not installed ("missing").
    """

    name: str
    pinned: str | None
    installed: str | None

    def line(self) -> str:
        pinned = self.pinned if self.pinned is not None else "not pinned"
        installed = self.installed if self.installed is not None else "missing"
        return f"MISMATCH {self.name} pinned={pinned} installed={installed}"


def normalize(name: str) -> str:
    """PEP 503 name normalisation."""
    return re.sub(r"[-_.]+", "-", name).lower()


def _version(name: str, version: str) -> str:
    if name == "torch" and version.endswith(TORCH_LOCAL_LABEL):
        return version[: -len(TORCH_LOCAL_LABEL)]
    return version


def _normalized_map(packages: dict[str, str]) -> dict[str, str]:
    out: dict[str, str] = {}
    for raw_name, version in packages.items():
        name = normalize(raw_name)
        if name in IGNORED:
            continue
        out[name] = _version(name, version)
    return out


def compare(lock: dict[str, str], installed: dict[str, str]) -> list[Mismatch]:
    """Return every difference between the pinned and the installed set, sorted by name.

    Names are compared after PEP 503 normalisation, a `+cpu` label on torch is
    ignored, and `pip` is ignored on both sides. The function is pure.
    """
    pinned = _normalized_map(lock)
    present = _normalized_map(installed)
    mismatches = []
    for name in sorted(pinned.keys() | present.keys()):
        want = pinned.get(name)
        have = present.get(name)
        if want != have:
            mismatches.append(Mismatch(name, want, have))
    return mismatches


def parse_lock(text: str) -> dict[str, str]:
    """Parse `name==version` lines; blank lines and `#` comments are skipped."""
    lock: dict[str, str] = {}
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        match = _LOCK_LINE.match(line)
        if match is None:
            raise ValueError(f"line {number} is not name==version: {line!r}")
        lock[match.group(1)] = match.group(2)
    return lock


def installed_packages() -> dict[str, str]:
    """Name and version of every distribution visible to this interpreter."""
    packages: dict[str, str] = {}
    for dist in importlib.metadata.distributions():
        name = dist.metadata["Name"]
        if name:
            packages[name] = dist.version
    return packages


def torch_cuda_version() -> tuple[str | None, str | None]:
    """Return (torch.version.cuda, error); error is set if torch cannot be imported."""
    try:
        import torch
    except Exception as exc:  # any import failure is reported, not raised
        return None, f"{type(exc).__name__}: {exc}"
    return torch.version.cuda, None


def main() -> int:
    python = ".".join(str(part) for part in sys.version_info[:3])
    print(f"python {python}")
    installed = installed_packages()
    by_norm = {normalize(name): version for name, version in installed.items()}
    for name in REPORTED:
        print(f"{name} {by_norm.get(name, 'missing')}")

    lines: list[str] = []
    if sys.version_info[:2] != (3, 12):
        lines.append(f"MISMATCH python pinned=3.12.x installed={python}")

    try:
        lock = parse_lock(LOCK_PATH.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        lines.append(f"MISMATCH requirements.lock unreadable: {exc}")
        lock = None
    if lock is not None:
        lines.extend(m.line() for m in compare(lock, installed))

    if "torch" in by_norm:
        cuda, error = torch_cuda_version()
        if error is not None:
            lines.append(f"MISMATCH torch-cuda pinned=none installed=unknown ({error})")
        elif cuda is not None:
            lines.append(f"MISMATCH torch-cuda pinned=none installed={cuda}")

    for line in lines:
        print(line)
    if lines:
        print("VENV CHECK: FAILED")
        return 1
    print("VENV CHECK: ok")
    return 0


if __name__ == "__main__":
    try:
        status = main()
    except Exception as exc:  # one-line error instead of a traceback
        print(f"VENV CHECK: error: {type(exc).__name__}: {exc}")
        print("VENV CHECK: FAILED")
        status = 1
    sys.exit(status)
