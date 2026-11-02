"""Config_Checker: compare the Checkpoint's config files with the Architecture_Constants.

Usage: python -m tools.check_config [--config PATH] [--tokenizer PATH]
                                    [--generation-config PATH]

Reads config.json, tokenizer.json and generation_config.json (default: the
Checkpoint files). Prints one line per check,
`<CONSTANT> <field> expected=<json> actual=<json|absent> ok|MISMATCH`, then
either `CONFIG CHECK: all constants match` (exit 0) or `CONFIG CHECK: FAILED`
followed by one line per failure (exit 1). A missing or invalid file is one
failure line, `<path>: <reason>`; the checks that need it still print, with
`actual=absent`. See Requirement 6 and the "Config_Checker" design section.

The eos checks name the file they read:
- `EOT_ID config.json eos_token_id contains 128009`: a scalar or a list that
  contains EOT_ID. The mirror's config.json has only 128009.
- `GENERATION_EOS_IDS generation_config.json eos_token_id`: exactly the list
  GENERATION_EOS_IDS (same length, same order). Each element is compared with
  `matches`, so 128001.0 counts as 128001 (numbers by value, as in criterion 2)
  and `true` never counts as an id. A scalar is a mismatch.
"""

from __future__ import annotations

import argparse
import json
import sys
from dataclasses import dataclass
from pathlib import Path

from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT
from tools.constants import BOS_ID, CHECKS, EOT_ID, GENERATION_EOS_IDS, SPECIAL_TEXTS

DEFAULT_CONFIG = REPO_ROOT / CHECKPOINT_DIR / "config.json"
DEFAULT_TOKENIZER = REPO_ROOT / CHECKPOINT_DIR / "tokenizer.json"
DEFAULT_GENERATION_CONFIG = REPO_ROOT / CHECKPOINT_DIR / "generation_config.json"


class _Absent:
    """Marker for a field that is not present in the file."""

    def __repr__(self) -> str:
        return "absent"


ABSENT = _Absent()


class InputFileError(Exception):
    """An input JSON file that cannot be read or is not a JSON object."""

    def __init__(self, path: str | Path, reason: str) -> None:
        super().__init__(f"{path}: {reason}")
        self.path = str(path)
        self.reason = reason


@dataclass(frozen=True)
class CheckResult:
    """One compared field. `source` is "config", "tokenizer" or "generation"."""

    constant: str
    field: str
    expected: object
    actual: object
    ok: bool
    source: str

    def _values(self) -> str:
        actual = "absent" if self.actual is ABSENT else _json(self.actual)
        return f"expected={_json(self.expected)} actual={actual}"

    def line(self) -> str:
        return f"{self.constant} {self.field} {self._values()} {'ok' if self.ok else 'MISMATCH'}"

    def failure(self) -> str:
        return f"{self.constant} {self.field} {self._values()}"


def _json(value: object) -> str:
    try:
        return json.dumps(value)
    except (TypeError, ValueError):
        return repr(value)


def matches(expected, actual) -> bool:
    """Requirement 6 criterion 2: bool only to bool, numbers exactly, strings exactly."""
    if isinstance(expected, bool):
        return isinstance(actual, bool) and actual == expected
    if isinstance(expected, int | float):
        return (
            isinstance(actual, int | float) and not isinstance(actual, bool) and actual == expected
        )
    if isinstance(expected, str):
        return isinstance(actual, str) and actual == expected
    return False


def _lookup(data: object, dotted: str) -> object:
    for key in dotted.split("."):
        if not isinstance(data, dict) or key not in data:
            return ABSENT
        data = data[key]
    return data


def _contains(container: object, expected: int) -> bool:
    if container is ABSENT:
        return False
    items = container if isinstance(container, list) else [container]
    return any(matches(expected, item) for item in items)


def _equals_list(expected: tuple, actual: object) -> bool:
    """A JSON list of the same length whose elements `match` position by position."""
    return (
        isinstance(actual, list)
        and len(actual) == len(expected)
        and all(matches(e, a) for e, a in zip(expected, actual, strict=True))
    )


def _added_token_text(tokenizer: object, token_id: int) -> object:
    tokens = _lookup(tokenizer, "added_tokens")
    if not isinstance(tokens, list):
        return ABSENT
    for entry in tokens:
        if isinstance(entry, dict) and matches(token_id, entry.get("id")):
            return entry.get("content", ABSENT)
    return ABSENT


def run_checks(
    config: dict | Exception,
    tokenizer: dict | Exception,
    generation_config: dict | Exception,
) -> list[CheckResult]:
    """Every check, in print order. An Exception stands for an unusable file."""
    cfg = ABSENT if isinstance(config, Exception) else config
    tok = ABSENT if isinstance(tokenizer, Exception) else tokenizer
    gen = ABSENT if isinstance(generation_config, Exception) else generation_config
    results = []
    for constant, field, expected in CHECKS:
        actual = _lookup(cfg, field)
        results.append(
            CheckResult(constant, field, expected, actual, matches(expected, actual), "config")
        )
    bos = _lookup(cfg, "bos_token_id")
    results.append(
        CheckResult("BOS_ID", "bos_token_id", BOS_ID, bos, matches(BOS_ID, bos), "config")
    )
    eos = _lookup(cfg, "eos_token_id")
    results.append(
        CheckResult(
            "EOT_ID",
            f"config.json eos_token_id contains {EOT_ID}",
            EOT_ID,
            eos,
            _contains(eos, EOT_ID),
            "config",
        )
    )
    gen_eos = _lookup(gen, "eos_token_id")
    results.append(
        CheckResult(
            "GENERATION_EOS_IDS",
            "generation_config.json eos_token_id",
            list(GENERATION_EOS_IDS),
            gen_eos,
            _equals_list(GENERATION_EOS_IDS, gen_eos),
            "generation",
        )
    )
    for token_id, text in SPECIAL_TEXTS.items():
        actual = _added_token_text(tok, token_id)
        results.append(
            CheckResult(
                f"SPECIAL_{token_id}",
                f"tokenizer.json added_tokens[{token_id}].content",
                text,
                actual,
                matches(text, actual),
                "tokenizer",
            )
        )
    return results


def load_json_object(path: str | Path) -> dict | InputFileError:
    """The parsed JSON object, or an InputFileError naming the path and reason."""
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return InputFileError(path, "file not found")
    except OSError as exc:
        return InputFileError(path, f"cannot read: {exc.strerror or exc}")
    except UnicodeDecodeError as exc:
        return InputFileError(path, f"not valid JSON: not UTF-8 ({exc.reason})")
    except json.JSONDecodeError as exc:
        return InputFileError(path, f"not valid JSON: {exc}")
    except (ValueError, RecursionError) as exc:
        return InputFileError(path, f"not valid JSON: {type(exc).__name__}: {exc}")
    if not isinstance(data, dict):
        return InputFileError(path, f"not a JSON object (top level is {type(data).__name__})")
    return data


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="check_config", description="Compare config.json with the Architecture_Constants."
    )
    parser.add_argument("--config", default=str(DEFAULT_CONFIG), help="path to config.json")
    parser.add_argument(
        "--tokenizer", default=str(DEFAULT_TOKENIZER), help="path to tokenizer.json"
    )
    parser.add_argument(
        "--generation-config",
        default=str(DEFAULT_GENERATION_CONFIG),
        help="path to generation_config.json",
    )
    args = parser.parse_args(argv)
    try:
        config = load_json_object(args.config)
        tokenizer = load_json_object(args.tokenizer)
        generation_config = load_json_object(args.generation_config)
        results = run_checks(config, tokenizer, generation_config)
        for result in results:
            print(result.line())
        broken = {"config": config, "tokenizer": tokenizer, "generation": generation_config}
        failures = [str(value) for value in broken.values() if isinstance(value, Exception)] + [
            result.failure()
            for result in results
            if not result.ok and not isinstance(broken[result.source], Exception)
        ]
    except Exception as exc:  # report, never a traceback
        print("CONFIG CHECK: FAILED")
        print(f"internal error: {type(exc).__name__}: {exc}")
        return 1
    if failures:
        print("CONFIG CHECK: FAILED")
        for failure in failures:
            print(failure)
        return 1
    print("CONFIG CHECK: all constants match")
    return 0


if __name__ == "__main__":
    sys.exit(main())
