"""Tests for tools/check_config.py: the Config_Checker (Requirement 6).

Sections, run in this order by `main`:
- examples: the named cases of criterion 2 and the Architecture_Constants
  against their own JSON renderings;
- Property 16: field matching rules, `matches` against an independent model;
- Property 17: every broken field is reported, by running the Config_Checker
  as a subprocess on mutated copies of the three Checkpoint files in a temp
  dir. The real Checkpoint files are only read, never written.
"""

from __future__ import annotations

import copy
import json
import math
import os
import random
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools.check_config import matches
from tools.checkpoint import CHECKPOINT_DIR, REPO_ROOT
from tools.constants import BOS_ID, CHECKS, EOT_ID, GENERATION_EOS_IDS, SPECIAL_TEXTS

# --- independent model of criterion 2 -------------------------------------


def json_kind(value: object) -> str:
    """The JSON type a Python value stands for. bool is checked before int on purpose."""
    if value is None:
        return "null"
    if type(value) is bool:
        return "boolean"
    if type(value) in (int, float):
        return "number"
    if type(value) is str:
        return "string"
    raise AssertionError(f"not a JSON scalar: {value!r}")


def model_matches(expected: object, actual: object) -> bool:
    """Same JSON kind, and equal: numbers as exact rationals, strings code point by code point."""
    kind = json_kind(expected)
    if kind != json_kind(actual):
        return False
    if kind == "boolean":
        return expected is actual
    if kind == "number":
        return Fraction(expected) == Fraction(actual)
    if kind == "string":
        return list(expected) == list(actual)
    return False


# --- generators -----------------------------------------------------------

FINITE = st.floats(allow_nan=False, allow_infinity=False)
EXPECTED = st.one_of(
    st.sampled_from([value for _, _, value in CHECKS]),
    st.booleans(),
    st.integers(),
    FINITE,
    st.text(max_size=12),
)
JSON_SCALAR = st.one_of(st.none(), st.booleans(), st.integers(), FINITE, st.text(max_size=12))


def number_texts(value: int | float) -> list[str]:
    """Other JSON spellings of a number: integer, decimal and exponent forms."""
    texts = [json.dumps(value)]
    if isinstance(value, float) and value.is_integer() and abs(value) < 1e300:
        texts += [str(int(value)), f"{int(value)}.0"]
    if isinstance(value, int):
        texts += [f"{value}.0", f"{value}e0"]
    if isinstance(value, float):
        texts += [f"{value:e}", repr(value).replace("e-0", "e-")]
    return texts


@st.composite
def near(draw: st.DrawFn, expected: object) -> object:
    """An actual value close to `expected`: the same value, another spelling, or a near miss."""
    if type(expected) is bool:
        options = [expected, not expected, int(expected), float(expected), json.dumps(expected)]
        return draw(st.sampled_from(options))
    if type(expected) in (int, float):
        candidates: list[object] = [expected, str(expected)]
        for text in number_texts(expected):
            parsed = json.loads(text)
            if math.isfinite(parsed):
                candidates.append(parsed)
        if isinstance(expected, int):
            candidates += [expected + 1, expected - 1, float(expected), expected == 1]
        else:
            candidates += [math.nextafter(expected, math.inf), math.nextafter(expected, -math.inf)]
        return draw(
            st.sampled_from([c for c in candidates if json_kind(c) != "number" or math.isfinite(c)])
        )
    text = str(expected)
    options = [text, text.swapcase(), text.upper(), text + " ", " " + text, text[:-1]]
    return draw(st.sampled_from(options))


@st.composite
def pairs(draw: st.DrawFn) -> tuple[object, object]:
    expected = draw(EXPECTED)
    actual = draw(st.one_of(near(expected), JSON_SCALAR))
    return expected, actual


# --- examples -------------------------------------------------------------


def examples(run: Run) -> None:
    named = [
        (500000.0, 500000, True),
        (500000, 500000.0, True),
        (1e-5, json.loads("1e-05"), True),
        (1e-5, json.loads("0.00001"), True),
        (1e-5, 1.0000000000000002e-05, False),
        (True, True, True),
        (True, 1, False),
        (True, "true", False),
        (False, 0, False),
        (1, True, False),
        (0, False, False),
        ("llama3", "llama3", True),
        ("llama3", "Llama3", False),
        ("silu", "SiLU", False),
        ("silu", None, False),
        (8192, "8192", False),
        (8192, None, False),
    ]
    for expected, actual, want in named:
        got = matches(expected, actual)
        run.check(got is want, f"matches({expected!r}, {actual!r}) is {got!r}, expected {want!r}")
    for constant, field, value in CHECKS:
        actual = json.loads(json.dumps(value))
        run.check(
            matches(value, actual) is True,
            f"{constant} {field}: {value!r} does not match its JSON rendering {actual!r}",
        )


# --- Property 16 ----------------------------------------------------------


# Feature: m1-toolchain-conversion, Property 16: Config field matching rules
# **Validates: Requirements 6.2**
@PBT
@given(pairs())
def property_16_config_field_matching_rules(pair: tuple[object, object]) -> None:
    expected, actual = pair
    got = matches(expected, actual)
    want = model_matches(expected, actual)
    assert got is want, f"matches({expected!r}, {actual!r}) returned {got!r}, model says {want!r}"


# --- Property 17 ----------------------------------------------------------

SOURCE_FILES = {
    "config": "config.json",
    "generation": "generation_config.json",
    "tokenizer": "tokenizer.json",
}
REAL_FILES = {source: REPO_ROOT / CHECKPOINT_DIR / name for source, name in SOURCE_FILES.items()}
SEED = 20241102
RANDOM_SETS = 40
ABSENT = object()  # a removed field


@dataclass(frozen=True)
class Field:
    """One check of the Config_Checker, written out from Requirement 6 and the design."""

    constant: str
    label: str
    source: str
    keys: tuple  # dict path, or ("added_tokens", <id>) for tokenizer.json
    expected: object


FIELDS: tuple[Field, ...] = (
    *(Field(c, f, "config", tuple(f.split(".")), v) for c, f, v in CHECKS),
    Field("BOS_ID", "bos_token_id", "config", ("bos_token_id",), BOS_ID),
    Field(
        "EOT_ID", f"config.json eos_token_id contains {EOT_ID}", "config", ("eos_token_id",), EOT_ID
    ),
    Field(
        "GENERATION_EOS_IDS",
        "generation_config.json eos_token_id",
        "generation",
        ("eos_token_id",),
        tuple(GENERATION_EOS_IDS),
    ),
    *(
        Field(
            f"SPECIAL_{i}",
            f"tokenizer.json added_tokens[{i}].content",
            "tokenizer",
            ("added_tokens", i),
            text,
        )
        for i, text in SPECIAL_TEXTS.items()
    ),
)


@dataclass(frozen=True)
class Case:
    """A set of field mutations, or one unusable file (`broken` = (source, mode))."""

    name: str
    mutations: tuple[tuple[Field, object], ...] = ()
    broken: tuple[str, str] | None = None


def slot(data: dict, field: Field) -> tuple[dict, str]:
    """The dict holding the field and its key."""
    if field.source == "tokenizer":
        token_id = field.keys[1]
        entries = [e for e in data["added_tokens"] if e.get("id") == token_id]
        assert len(entries) == 1, f"tokenizer.json has {len(entries)} entries with id {token_id}"
        return entries[0], "content"
    for key in field.keys[:-1]:
        data = data[key]
    return data, field.keys[-1]


def get(data: dict, field: Field) -> object:
    parent, key = slot(data, field)
    return parent.get(key, ABSENT)


def put(data: dict, field: Field, value: object) -> None:
    parent, key = slot(data, field)
    if value is ABSENT:
        del parent[key]
    else:
        parent[key] = value


def same_type(value: object) -> object:
    """A different value of the same JSON type."""
    if isinstance(value, bool):
        return not value
    if isinstance(value, int):
        return value + 1
    if isinstance(value, float):
        return math.nextafter(value, math.inf)
    if isinstance(value, str):
        return value.swapcase() if value.swapcase() != value else value + "x"
    if isinstance(value, list):
        return list(reversed(value))
    raise AssertionError(f"no same-type mutation for {value!r}")


def other_type(value: object) -> object:
    """The value spelled as a different JSON type."""
    if isinstance(value, bool):
        return int(value)
    if isinstance(value, int | float):
        return json.dumps(value)
    if isinstance(value, str):
        return 0
    if isinstance(value, list):
        return value[-1]
    raise AssertionError(f"no other-type mutation for {value!r}")


EXTRA_VARIANTS: dict[str, list[tuple[str, object]]] = {
    "EOT_ID": [("list without 128009", [128001, 128008]), ("boolean", True)],
    "GENERATION_EOS_IDS": [
        ("id added", [128001, 128008, 128009, 128009]),
        ("id missing", [128001, 128009]),
        ("boolean id", [128001, 128008, True]),
    ],
}


def variants(field: Field, real: object) -> list[tuple[str, object]]:
    return [
        ("same type", same_type(real)),
        ("other type", other_type(real)),
        ("removed", ABSENT),
        *EXTRA_VARIANTS.get(field.constant, []),
    ]


def build_cases(real: dict[str, dict]) -> list[Case]:
    cases = [Case("unmodified Checkpoint")]
    for field in FIELDS:
        for kind, value in variants(field, get(real[field.source], field)):
            cases.append(Case(f"{field.constant} {kind}", ((field, value),)))
    rng = random.Random(SEED)
    for _ in range(RANDOM_SETS):
        chosen = rng.sample(FIELDS, rng.choice((2, 3)))
        mutations = []
        for field in chosen:
            kind, value = rng.choice(variants(field, get(real[field.source], field)))
            mutations.append((field, value))
        name = " + ".join(f.constant for f in chosen)
        cases.append(Case(f"set {name}", tuple(mutations)))
    for source in SOURCE_FILES:
        cases.append(Case(f"{SOURCE_FILES[source]} missing", broken=(source, "missing")))
        cases.append(Case(f"{SOURCE_FILES[source]} invalid JSON", broken=(source, "invalid")))
    cases.append(Case("config.json not an object", broken=("config", "not object")))
    return cases


def clone(source: str, data: dict) -> dict:
    if source == "tokenizer":  # only added_tokens is ever mutated
        return {**data, "added_tokens": [dict(e) for e in data["added_tokens"]]}
    return copy.deepcopy(data)


def tokenizer_text(data: dict, rest: str) -> str:
    """tokenizer.json text; the 17 MB of unchanged keys are serialised once, in `rest`."""
    return '{"added_tokens": ' + json.dumps(data["added_tokens"], ensure_ascii=False) + rest


def render(value: object) -> str:
    return "absent" if value is ABSENT else json.dumps(value)


def expected_output(case: Case, real: dict[str, dict]) -> tuple[list[str], list[str]]:
    """The check lines, and the failure lines (a file failure is `<path>: ` plus reason)."""
    data = {source: clone(source, real[source]) for source in SOURCE_FILES}
    for field, value in case.mutations:
        put(data[field.source], field, value)
    broken_source = case.broken[0] if case.broken else None
    mutated = {field.constant for field, _ in case.mutations}
    lines, failures = [], []
    for field in FIELDS:
        actual = ABSENT if field.source == broken_source else get(data[field.source], field)
        values = f"expected={json.dumps(field.expected)} actual={render(actual)}"
        bad = field.constant in mutated or field.source == broken_source
        lines.append(f"{field.constant} {field.label} {values} {'MISMATCH' if bad else 'ok'}")
        if field.constant in mutated:
            failures.append(f"{field.constant} {field.label} {values}")
    return lines, failures


REASONS = {
    "missing": "file not found",
    "invalid": "not valid JSON",
    "not object": "not a JSON object",
}


def materialize(
    case: Case, real: dict[str, dict], base: dict[str, Path], rest: str, workdir: Path
) -> dict[str, Path]:
    """Write the mutated or broken files of `case` into `workdir`; the rest are the base copies."""
    paths = dict(base)
    touched: dict[str, dict] = {}
    for field, value in case.mutations:
        data = touched.setdefault(field.source, clone(field.source, real[field.source]))
        put(data, field, value)
    for source, data in touched.items():
        path = workdir / SOURCE_FILES[source]
        text = tokenizer_text(data, rest) if source == "tokenizer" else json.dumps(data, indent=2)
        path.write_text(text, encoding="utf-8")
        paths[source] = path
    if case.broken:
        source, mode = case.broken
        path = workdir / SOURCE_FILES[source]
        if mode == "invalid":
            text = base[source].read_text(encoding="utf-8")
            path.write_text(text[: min(len(text) // 2, 4096)], encoding="utf-8")
        elif mode == "not object":
            path.write_text("[1, 2]\n", encoding="utf-8")
        paths[source] = path
    return paths


def run_checker(paths: dict[str, Path]) -> subprocess.CompletedProcess:
    env = dict(
        os.environ,
        PYTHONPATH=str(REPO_ROOT),
        PYTHONPYCACHEPREFIX=str(REPO_ROOT / "build" / "pycache"),
    )
    command = [
        sys.executable, "-m", "tools.check_config",
        "--config", str(paths["config"]),
        "--tokenizer", str(paths["tokenizer"]),
        "--generation-config", str(paths["generation"]),
    ]  # fmt: skip
    return subprocess.run(
        command, cwd=REPO_ROOT, env=env, capture_output=True, text=True, timeout=300, check=False
    )


def judge(case: Case, real: dict[str, dict], paths: dict[str, Path], proc) -> list[str]:
    """Problems with one run; empty when it behaves as Property 17 says."""
    problems = []
    if "Traceback" in proc.stdout + proc.stderr:
        problems.append("traceback in output")
    if proc.stderr:
        problems.append(f"stderr not empty: {proc.stderr.strip()[:300]!r}")
    lines = proc.stdout.splitlines()
    want_lines, want_failures = expected_output(case, real)
    n = len(want_lines)
    for i, want in enumerate(want_lines):
        got = lines[i] if i < len(lines) else "<missing line>"
        if got != want:
            problems.append(f"check line {i + 1}: got {got!r}, expected {want!r}")
            break
    tail = lines[n:]
    if not case.mutations and not case.broken:
        if proc.returncode != 0:
            problems.append(f"exit status {proc.returncode}, expected 0")
        if tail != ["CONFIG CHECK: all constants match"]:
            problems.append(f"after the checks got {tail!r}")
        return problems
    if proc.returncode == 0:
        problems.append("exit status 0, expected non-zero")
    if not tail or tail[0] != "CONFIG CHECK: FAILED":
        problems.append(f"line {n + 1} is {tail[:1]!r}, expected 'CONFIG CHECK: FAILED'")
        return problems
    failures = tail[1:]
    if case.broken:
        source, mode = case.broken
        prefix = f"{paths[source]}: {REASONS[mode]}"
        if len(failures) != 1 or not failures[0].startswith(prefix):
            problems.append(f"failure lines {failures!r}, expected one starting {prefix!r}")
    elif failures != want_failures:
        problems.append(f"failure lines {failures!r}, expected {want_failures!r}")
    return problems


# Feature: m1-toolchain-conversion, Property 17: Every broken config field is reported
# **Validates: Requirements 6.1, 6.3, 6.4, 6.5, 6.6, 6.9**
def property_17_every_broken_config_field_is_reported(run: Run) -> None:
    title = "Property 17: Every broken config field is reported"
    with tempfile.TemporaryDirectory(prefix="cobotron-config-check-") as tmp:
        root = Path(tmp)
        base = {}
        for source, real_path in REAL_FILES.items():
            base[source] = root / "base" / SOURCE_FILES[source]
            base[source].parent.mkdir(exist_ok=True)
            shutil.copyfile(real_path, base[source])
        real = {s: json.loads(p.read_text(encoding="utf-8")) for s, p in base.items()}
        rest_keys = {k: v for k, v in real["tokenizer"].items() if k != "added_tokens"}
        rest = ", " + json.dumps(rest_keys, ensure_ascii=False)[1:]
        cases = build_cases(real)

        def one(index_case: tuple[int, Case]) -> tuple[Case, list[str]]:
            index, case = index_case
            workdir = root / f"case-{index:03d}"
            workdir.mkdir()
            try:
                paths = materialize(case, real, base, rest, workdir)
                return case, judge(case, real, paths, run_checker(paths))
            finally:
                shutil.rmtree(workdir)

        workers = min(8, os.cpu_count() or 1)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            results = list(pool.map(one, enumerate(cases)))
    failed = 0
    for case, problems in results:
        if problems:
            failed += 1
            run.check(False, f"{title}: {case.name}: " + "; ".join(problems))
    if failed == 0:
        print(f"ok {title} ({len(results)} checker runs)", flush=True)


def main() -> None:
    run = Run()
    examples(run)
    run.property(
        property_16_config_field_matching_rules, "Property 16: Config field matching rules"
    )
    property_17_every_broken_config_field_is_reported(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
