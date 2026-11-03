"""Common shape of the Python test drivers in the M1 test suite.

A driver creates a `Run`, records checks with `Run.check`, runs hypothesis
properties with `Run.property`, and ends with `Run.finish(driver_name(__file__))`.
Hypothesis runs without pytest: a failing property becomes a `Run.check`
failure whose message holds the falsifying example. See "Testing Strategy"
in the M1 design.
"""

from __future__ import annotations

import os
import sys
from collections.abc import Callable
from pathlib import Path
from typing import NoReturn

from hypothesis import HealthCheck, settings
from hypothesis.configuration import set_hypothesis_home_dir
from hypothesis.reporting import with_reporter

# database=None keeps examples out of .hypothesis/, but hypothesis still caches
# its Unicode tables in its home directory; keep that under build/ instead.
set_hypothesis_home_dir(str(Path(__file__).resolve().parents[2] / "build" / "hypothesis"))

# Two property profiles, selected by the COBOTRON_PBT environment variable
# (M2 design, Testing Strategy): `fast` (~50 examples) is what each per-task
# gate runs; `full` (the default, ~200 examples) is what the M2 checkpoints
# and the milestone gate run. Any unset or unrecognised value is treated as
# `full`, so an ordinary run keeps the pre-M2 example count.
_PBT_PROFILE = os.environ.get("COBOTRON_PBT", "full").strip().lower()
PBT_MAX_EXAMPLES = 50 if _PBT_PROFILE == "fast" else 200

PBT = settings(
    max_examples=PBT_MAX_EXAMPLES,
    derandomize=True,
    database=None,
    deadline=None,
    suppress_health_check=[HealthCheck.too_slow],
)


def driver_name(path: str | Path) -> str:
    """`test_weight_layout.py` -> `WEIGHT-LAYOUT` (Requirement 18 criterion 4)."""
    stem = Path(path).stem
    for prefix in ("test_", "test-"):
        if stem.startswith(prefix):
            stem = stem[len(prefix) :]
            break
    return stem.upper().replace("_", "-")


class Run:
    """Collects check results for one driver run."""

    def __init__(self) -> None:
        self.failures = 0

    def check(self, cond: bool, msg: str) -> bool:
        """Record a failure and print `FAIL <msg>` when `cond` is false. Never raises."""
        if not cond:
            self.failures += 1
            print(f"FAIL {msg}", flush=True)
        return bool(cond)

    def property(self, test: Callable[[], None], title: str) -> bool:
        """Run a `@given`-decorated function; a failure becomes a `check` failure.

        The message carries the exception and the falsifying example, which
        hypothesis reports either through its reporter or as exception notes.
        """
        reported: list[str] = []
        try:
            with with_reporter(lambda value: reported.append(str(value))):
                test()
        except Exception as exc:
            details: list[str] = []
            for line in [*reported, *getattr(exc, "__notes__", [])]:
                if line not in details:
                    details.append(line)
            message = f"{title}: {type(exc).__name__}: {exc}"
            if details:
                message += "\n" + "\n".join(details)
            return self.check(False, message)
        print(f"ok {title}", flush=True)
        return True

    def finish(self, name: str) -> NoReturn:
        """Print the pass line and exit 0, or the failure count and exit 1."""
        sys.stdout.flush()
        if self.failures == 0:
            print(f"{name} TESTS: all passed", flush=True)
            sys.exit(0)
        print(f"{name} TESTS: FAILED ({self.failures} failed checks)", flush=True)
        sys.exit(1)
