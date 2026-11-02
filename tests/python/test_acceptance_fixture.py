"""Acceptance fixture test (Requirement 16).

Sections, in order:

- fields: `tests/fixtures/acceptance.json` records every field of Requirement 16
  criterion 5, and the fields agree with each other and with the Checkpoint:
  `prompt_id_count == len(prompt_ids)`, `prompt_ids[0] == BOS_ID` (once),
  `stop_id` in the `generation_config.json` EOS list, `answer_text` equal to the
  `tokenizers` decode of `answer_ids`, the hashes equal to the Checkpoint files,
  the settings equal to the Fixture_Generator constants and the versions equal
  to the installed packages. The fixture is only read, never written.
- Property 23: `argmax_lowest`, the greedy choice of the Fixture_Generator,
  against a plain Python scan over the logits as a list. NaN logits are refused.
- Property 24: `serialize` is canonical (sorted keys, two-space indent, UTF-8,
  one trailing newline, independent of dict insertion order, round trip
  through `json.loads`), and `write_fixture` never clobbers: absent or equal
  content is written through a temporary file and a rename (new inode), and
  different content is refused with exactly the differing field paths while
  the existing file keeps its bytes and inode. All writes go to temp dirs
  under `build/test-tmp/`; the committed fixtures are only read.

The model is not loaded; the test reads the fixture, the tokenizer and the
Checkpoint files' bytes only.
"""

from __future__ import annotations

import hashlib
import importlib.metadata
import json
import math
import os
import shutil
import socket
import tempfile
from pathlib import Path

import numpy as np
import tokenizers
import torch
from harness import PBT, Run, driver_name
from hypothesis import given
from hypothesis import strategies as st

from tools import make_fixtures as mf
from tools.constants import BOS_ID, GENERATION_EOS_IDS, VOCAB_SIZE

REPO = Path(__file__).resolve().parents[2]
FIXTURE = REPO / "tests" / "fixtures" / mf.ACCEPTANCE_NAME
CHECKPOINT = mf.DEFAULT_CHECKPOINT

# Requirement 16 criterion 5, in the schema's (sorted) key order.
FIELDS = (
    "answer_ids",
    "answer_text",
    "attention_implementation",
    "checkpoint_sha256",
    "date_string",
    "max_new_tokens",
    "prompt",
    "prompt_id_count",
    "prompt_ids",
    "prompt_text",
    "stop_id",
    "torch_threads",
    "versions",
)
PACKAGES = ("tokenizers", "torch", "transformers")


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while chunk := handle.read(1 << 24):
            digest.update(chunk)
    return digest.hexdigest()


def _is_id_list(value) -> bool:
    return isinstance(value, list) and all(type(v) is int and 0 <= v < VOCAB_SIZE for v in value)


# --- fields (Requirement 16 criterion 5) ---------------------------------------


def check_fields(run: Run) -> None:
    title = "fields"
    if not run.check(FIXTURE.is_file(), f"{title}: {FIXTURE.relative_to(REPO)} is missing"):
        return
    fx = json.loads(FIXTURE.read_bytes().decode("utf-8"))
    if not run.check(isinstance(fx, dict), f"{title}: fixture is not a JSON object"):
        return
    missing = [k for k in FIELDS if k not in fx]
    extra = sorted(set(fx) - set(FIELDS))
    run.check(not missing, f"{title}: missing fields {missing}")
    run.check(not extra, f"{title}: unexpected fields {extra}")
    if missing:
        return

    prompt_ids, answer_ids = fx["prompt_ids"], fx["answer_ids"]
    run.check(_is_id_list(prompt_ids) and prompt_ids, f"{title}: prompt_ids is not a list of ids")
    run.check(_is_id_list(answer_ids), f"{title}: answer_ids is not a list of ids")
    run.check(
        fx["prompt_id_count"] == len(prompt_ids),
        f"{title}: prompt_id_count {fx['prompt_id_count']} != len(prompt_ids) {len(prompt_ids)}",
    )
    run.check(
        prompt_ids[:1] == [BOS_ID] and prompt_ids.count(BOS_ID) == 1,
        f"{title}: prompt_ids must start with BOS {BOS_ID} and contain it once",
    )

    gen_config = json.loads((CHECKPOINT / "generation_config.json").read_text(encoding="utf-8"))
    eos = gen_config["eos_token_id"]
    eos = eos if isinstance(eos, list) else [eos]
    run.check(
        eos == list(GENERATION_EOS_IDS),
        f"{title}: generation_config.json eos_token_id {eos} != {list(GENERATION_EOS_IDS)}",
    )
    run.check(fx["stop_id"] in eos, f"{title}: stop_id {fx['stop_id']} not in EOS list {eos}")
    run.check(
        not set(answer_ids) & set(eos), f"{title}: answer_ids contain an EOS id (stop id excluded)"
    )
    run.check(
        len(answer_ids) + 1 <= fx["max_new_tokens"],
        f"{title}: {len(answer_ids)} answer ids plus the stop id exceed max_new_tokens",
    )

    plain = tokenizers.Tokenizer.from_file(str(CHECKPOINT / "tokenizer.json"))
    decoded = plain.decode(answer_ids, skip_special_tokens=False)
    run.check(
        fx["answer_text"] == decoded,
        f"{title}: answer_text {fx['answer_text']!r} != tokenizers decode {decoded!r}",
    )
    encoded = plain.encode(fx["prompt_text"], add_special_tokens=False).ids
    run.check(encoded == prompt_ids, f"{title}: prompt_ids differ from encoding prompt_text")

    settings = {
        "prompt": mf.PROMPT,
        "date_string": mf.DATE_STRING,
        "max_new_tokens": mf.MAX_NEW_TOKENS,
        "torch_threads": mf.TORCH_THREADS,
        "attention_implementation": mf.ATTN,
    }
    for key, expected in settings.items():
        run.check(fx[key] == expected, f"{title}: {key} {fx[key]!r} != {expected!r}")

    installed = {p: importlib.metadata.version(p) for p in PACKAGES}
    run.check(
        fx["versions"] == installed, f"{title}: versions {fx['versions']} != installed {installed}"
    )

    hashes = fx["checkpoint_sha256"]
    run.check(
        isinstance(hashes, dict) and sorted(hashes) == sorted(mf.ACCEPTANCE_FILES),
        f"{title}: checkpoint_sha256 must name exactly {list(mf.ACCEPTANCE_FILES)}",
    )
    for name in mf.ACCEPTANCE_FILES:
        actual = _sha256(CHECKPOINT / name)
        run.check(
            hashes.get(name) == actual,
            f"{title}: checkpoint_sha256[{name}] {hashes.get(name)} != file {actual}",
        )
    if run.failures == 0:
        print(
            f"ok {title}: {len(FIELDS)} fields, {len(prompt_ids)} prompt ids, "
            f"{len(answer_ids)} answer ids, stop {fx['stop_id']}",
            flush=True,
        )


# --- Property 23 -----------------------------------------------------------------


def lowest_max_index(values: list[float]) -> int:
    """The model: scan left to right, move only on a strictly greater value."""
    best = 0
    for i in range(1, len(values)):
        if values[i] > values[best]:
            best = i
    return best


F32_MAX = float(np.finfo(np.float32).max)
F32_TINY = float(np.finfo(np.float32).smallest_subnormal)
# A small pool makes repeated maxima, signed zeros and infinities common.
POOL = (0.0, -0.0, 1.0, -1.0, 2.5, F32_MAX, -F32_MAX, F32_TINY, -F32_TINY, math.inf, -math.inf)
values = st.one_of(st.sampled_from(POOL), st.floats(width=32, allow_nan=False))
vectors = st.one_of(
    st.lists(values, min_size=1, max_size=512),
    st.builds(lambda v, n: [v] * n, values, st.integers(1, 512)),  # all values equal
)
dtypes = st.sampled_from((torch.float32, torch.float64))


@st.composite
def vocab_vectors(draw):
    """Vocabulary-sized float32 logits with a few planted maxima."""
    rng = np.random.default_rng(draw(st.integers(0, 2**32 - 1)))
    logits = rng.standard_normal(VOCAB_SIZE, dtype=np.float32) * 4
    top = draw(st.sampled_from((20.0, math.inf, 0.0)))
    if top == 0.0:  # a maximum of -0.0 and 0.0 among negative values
        logits = -np.abs(logits) - 1
    count = draw(st.integers(1, 5))
    for k, i in enumerate(rng.choice(VOCAB_SIZE, size=count, replace=False)):
        logits[i] = -0.0 if top == 0.0 and k % 2 else top
    return logits


def property_23_greedy_tie_break(run: Run) -> None:
    # Feature: m1-toolchain-conversion, Property 23: Greedy choice takes the lowest id among maxima
    # **Validates: Requirements 16.4, 16.5**
    title = "Property 23"

    @PBT
    @given(vectors, dtypes)
    def lowest_id_among_maxima(xs: list[float], dtype) -> None:
        logits = torch.tensor(xs, dtype=dtype)
        got = mf.argmax_lowest(logits)
        expected = lowest_max_index(logits.tolist())
        assert got == expected, f"argmax_lowest {got} != model {expected} for {logits.tolist()}"

    @PBT
    @given(vocab_vectors())
    def lowest_id_vocab_sized(logits) -> None:
        got = mf.argmax_lowest(torch.from_numpy(logits))
        expected = lowest_max_index(logits.tolist())
        assert got == expected, f"argmax_lowest {got} != model {expected}"

    @PBT
    @given(st.lists(values, min_size=1, max_size=64), st.data())
    def nan_refused(xs: list[float], data) -> None:
        at = data.draw(st.integers(0, len(xs)))
        logits = torch.tensor([*xs[:at], math.nan, *xs[at:]], dtype=torch.float32)
        try:
            got = mf.argmax_lowest(logits)
        except mf.FixtureError as exc:
            assert "NaN" in str(exc), str(exc)
        else:
            raise AssertionError(f"NaN at {at} not refused, returned {got}")

    run.property(lowest_id_among_maxima, f"{title}: lowest id among maxima, length 1 to 512")
    run.property(lowest_id_vocab_sized, f"{title}: lowest id among maxima, {VOCAB_SIZE} logits")
    run.property(nan_refused, f"{title}: NaN logits are refused")

    examples = (
        ([5.0], 0),
        ([0.0, -0.0], 0),
        ([-0.0, 0.0], 0),
        ([-math.inf] * 3, 0),
        ([1.0, math.inf, math.inf], 1),
        ([3.0, 7.0, 7.0, 7.0], 1),
    )
    for xs, expected in examples:
        got = mf.argmax_lowest(torch.tensor(xs))
        run.check(got == expected, f"{title}: argmax_lowest({xs}) = {got}, expected {expected}")


# --- Property 24 -----------------------------------------------------------------

TMP_ROOT = REPO / "build" / "test-tmp"
COMMITTED = (FIXTURE, REPO / "tests" / "fixtures" / mf.TOKENIZER_NAME)
LABEL = mf.ACCEPTANCE_NAME

# Strings: any UTF-8-encodable text (non-BMP included), plus a pool of awkward ones.
AWKWARD = ("", "ł", "Zażółć gęślą jaźń", "😀", "\U0010ffff", "\u2028", "\x00", '"\\/', "\t\n\r")
texts = st.one_of(st.sampled_from(AWKWARD), st.text(st.characters(codec="utf-8"), max_size=12))
keys = st.one_of(st.sampled_from(AWKWARD), st.text(st.characters(codec="utf-8"), max_size=6))
plain_keys = keys.filter(lambda k: k != "cases")
BIG = (0, 1, -1, 2**31, 2**63 - 1, 2**63, -(2**63), 2**64, 10**40, -(10**40))
# False/0 and True/1 are equal under Python `==` but not as JSON; keep them common.
leaves = st.one_of(
    st.none(),
    st.sampled_from((False, True, 0, 1)),
    st.sampled_from((False, True, 0, 1)),
    st.sampled_from(BIG),
    st.integers(-(2**130), 2**130),
    texts,
)
json_values = st.recursive(
    leaves,
    lambda inner: st.one_of(st.lists(inner, max_size=4), st.dictionaries(keys, inner, max_size=4)),
    max_leaves=12,
)
case_lists = st.lists(st.dictionaries(keys, json_values, max_size=4), max_size=4)


@st.composite
def fixture_objects(draw):
    """A top-level object as the fixtures have; sometimes with a `cases` list of objects."""
    obj = draw(st.dictionaries(plain_keys, json_values, max_size=6))
    if draw(st.booleans()):
        obj["cases"] = draw(case_lists)
    return obj


def _same(a, b) -> bool:
    """Equal as JSON, types included: `True` is not `1`, `[]` is not `{}`."""
    if type(a) is not type(b):
        return False
    if isinstance(a, dict):
        return a.keys() == b.keys() and all(_same(a[k], b[k]) for k in a)
    if isinstance(a, list):
        return len(a) == len(b) and all(_same(x, y) for x, y in zip(a, b, strict=True))
    return a == b


def _reordered(value, rnd):
    """The same value with every dict rebuilt in a shuffled insertion order."""
    if isinstance(value, dict):
        items = list(value.items())
        rnd.shuffle(items)
        return {k: _reordered(v, rnd) for k, v in items}
    if isinstance(value, list):
        return [_reordered(v, rnd) for v in value]
    return value


def _all_strings(value):
    if isinstance(value, dict):
        for k, v in value.items():
            yield k
            yield from _all_strings(v)
    elif isinstance(value, list):
        for v in value:
            yield from _all_strings(v)
    elif isinstance(value, str):
        yield value


def _key_orders(data: bytes) -> list[list[str]]:
    orders: list[list[str]] = []

    def hook(pairs):
        orders.append([k for k, _ in pairs])
        return dict(pairs)

    json.loads(data.decode("utf-8"), object_pairs_hook=hook)
    return orders


def _changed(value, draw):
    """A value that differs from `value` as JSON; type flips (bool <-> int) included."""
    options = [[value]]
    # Type-only flips (equal under Python `==`, different JSON) get three weights.
    if type(value) is bool:
        options.extend([int(value)] * 3)
    elif type(value) is int:
        options.append(value + 1)
        if value in (0, 1):
            options.extend([bool(value)] * 3)
    elif isinstance(value, str):
        options.append(value + "ł")
    elif value is None:
        options.extend((0, False, ""))
    elif isinstance(value, dict):
        options.append(list(value.values()))
    elif isinstance(value, list):
        options.append({})
    return draw(st.sampled_from(options))


def _fresh_key(taken, draw) -> str:
    key = draw(plain_keys)
    while key in taken or key == "cases":
        key += "+"
    return key


@st.composite
def fixture_changes(draw):
    """(old, new, expected paths in write_fixture's order); new differs from old.

    The expected paths come from the edits themselves: each top-level key and
    each `cases[i].key` is edited at most once, and a case added or dropped at
    the end is `cases[i]`.
    """
    old = draw(fixture_objects())
    new = json.loads(json.dumps(old))
    top: dict[str, list[str]] = {}  # top-level key -> its paths
    for key in list(old):
        if key == "cases":
            continue
        op = draw(st.sampled_from(("keep", "keep", "change", "delete")))
        if op == "change":
            new[key] = _changed(old[key], draw)
            top[key] = [key]
        elif op == "delete":
            del new[key]
            top[key] = [key]
    for _ in range(draw(st.integers(0, 2))):
        key = _fresh_key(set(old) | set(new), draw)
        new[key] = draw(json_values)
        top[key] = [key]

    if "cases" in old:
        cases, n = new["cases"], len(old["cases"])
        op = draw(st.sampled_from(("keep", "fields", "append", "drop", "remove")))
        if op == "fields":
            paths = []
            for i, case in enumerate(cases):
                edited = set()
                for k in list(case):
                    sub = draw(st.sampled_from(("keep", "keep", "change", "delete")))
                    if sub == "change":
                        case[k] = _changed(case[k], draw)
                    elif sub == "delete":
                        del case[k]
                    if sub != "keep":
                        edited.add(k)
                if draw(st.booleans()):
                    k = _fresh_key(set(old["cases"][i]), draw)
                    case[k] = draw(json_values)
                    edited.add(k)
                paths.extend(f"cases[{i}].{k}" for k in sorted(edited))
            if paths:
                top["cases"] = paths
        elif op == "append":
            cases.append(draw(st.dictionaries(keys, json_values, max_size=3)))
            top["cases"] = [f"cases[{n}]"]
        elif op == "drop" and n:
            cases.pop()
            top["cases"] = [f"cases[{n - 1}]"]
        elif op == "remove":
            del new["cases"]
            top["cases"] = ["cases"]
    elif draw(st.booleans()):
        new["cases"] = draw(case_lists)
        top["cases"] = ["cases"]

    if not top:  # at least one difference
        key = _fresh_key(set(old), draw)
        new[key] = draw(json_values)
        top[key] = [key]
    expected = [p for key in sorted(top) for p in top[key]]
    return old, _reordered(new, draw(st.randoms(use_true_random=False))), expected


def _tmp_dir() -> Path:
    TMP_ROOT.mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix="acceptance-fixture-", dir=TMP_ROOT))


def _target(directory: Path) -> Path:
    path = (directory / LABEL).resolve()
    assert path.is_relative_to(TMP_ROOT.resolve()), f"refusing to write outside {TMP_ROOT}: {path}"
    return path


def property_24_serialization_no_clobber(run: Run) -> None:
    # Feature: m1-toolchain-conversion, Property 24: Fixture serialization is canonical and write_fixture never clobbers  # noqa: E501
    # **Validates: Requirements 16.7, 16.10**
    title = "Property 24"
    committed_before = {p: p.read_bytes() for p in COMMITTED if p.is_file()}
    # A very short host name (this machine's is one letter) occurs by chance in
    # any JSON text, so it is only searched for when it has at least 4 characters.
    forbidden = [s for s in (str(REPO), socket.gethostname()) if len(s) >= 4]

    @PBT
    @given(fixture_objects(), st.randoms(use_true_random=False))
    def canonical(obj, rnd) -> None:
        out = mf.serialize(obj)
        text = out.decode("utf-8")  # valid UTF-8
        assert out == mf.serialize(_reordered(obj, rnd)), "bytes depend on dict insertion order"
        assert out == mf.serialize(obj), "two calls gave different bytes"
        parsed = json.loads(text)
        assert _same(parsed, obj), f"round trip changed the value: {parsed!r}"
        assert mf.serialize(parsed) == out, "serialize(json.loads(serialize(x))) != serialize(x)"
        assert out.endswith(b"\n") and not out.endswith(b"\n\n"), "not exactly one final newline"
        assert b"\r" not in out, "carriage return in output"
        for order in _key_orders(out):
            assert order == sorted(order), f"keys not sorted: {order}"
        for line in text.split("\n")[:-1]:
            indent = len(line) - len(line.lstrip(" "))
            assert indent % 2 == 0 and not line.startswith("\t"), f"bad indent: {line!r}"
        assert text == json.dumps(obj, sort_keys=True, indent=2, ensure_ascii=False) + "\n"
        own = "\n".join(_all_strings(obj))
        for word in forbidden:
            assert word in own or word not in text, f"{word!r} injected into the output"

    @PBT
    @given(fixture_objects(), st.sampled_from(("absent", "canonical", "compact")))
    def writes_absent_or_equal(obj, state) -> None:
        directory = _tmp_dir()
        try:
            path = _target(directory)
            content = mf.serialize(obj)
            old_ino = None
            if state != "absent":
                old = content if state == "canonical" else json.dumps(obj).encode("utf-8")
                path.write_bytes(old)
                old_ino = path.stat().st_ino
            mf.write_fixture(path, content, LABEL)
            assert path.read_bytes() == content, f"{state}: file does not hold the new bytes"
            if old_ino is not None:
                assert path.stat().st_ino != old_ino, f"{state}: rewritten in place, same inode"
            left = sorted(os.listdir(directory))
            assert left == [LABEL], f"{state}: files left behind: {left}"
        finally:
            shutil.rmtree(directory)

    @PBT
    @given(fixture_changes())
    def refuses_different(change) -> None:
        old, new, expected = change
        directory = _tmp_dir()
        try:
            path = _target(directory)
            old_bytes = mf.serialize(old)
            path.write_bytes(old_bytes)
            before = path.stat()
            try:
                mf.write_fixture(path, mf.serialize(new), LABEL)
            except mf.FixtureError as exc:
                message = str(exc)
            else:
                raise AssertionError(f"different content was written; expected {expected}")
            want = f"{LABEL} differs in: {', '.join(expected)}"
            assert message == want, f"message {message!r} != {want!r}"
            after = path.stat()
            assert path.read_bytes() == old_bytes, "existing file bytes changed"
            assert (after.st_ino, after.st_mtime_ns) == (before.st_ino, before.st_mtime_ns), (
                "existing file was replaced or touched"
            )
            left = sorted(os.listdir(directory))
            assert left == [LABEL], f"files left behind: {left}"
        finally:
            shutil.rmtree(directory)

    run.property(canonical, f"{title}: serialize is canonical and round-trips")
    run.property(writes_absent_or_equal, f"{title}: absent or equal content is written by rename")
    run.property(refuses_different, f"{title}: different content is refused with its field paths")

    # Fixed examples: type-only changes and the whole-file fallback.
    for old, new, want in (
        ({"a": True}, {"a": 1}, "a"),
        ({"a": 0}, {"a": False}, "a"),
        ({"a": {"b": [1, True]}}, {"a": {"b": [1, 1]}}, "a"),
        ({"cases": [{"x": 1}]}, {"cases": [{"x": True}]}, "cases[0].x"),
        ([1], {"a": 1}, "(whole file)"),
    ):
        directory = _tmp_dir()
        try:
            path = _target(directory)
            path.write_bytes(mf.serialize(old))
            try:
                mf.write_fixture(path, mf.serialize(new), LABEL)
                got = None
            except mf.FixtureError as exc:
                got = str(exc)
            run.check(
                got == f"{LABEL} differs in: {want}" and path.read_bytes() == mf.serialize(old),
                f"{title}: {old!r} -> {new!r}: got {got!r}, expected fields {want!r}",
            )
        finally:
            shutil.rmtree(directory)

    # The committed fixtures are canonical, and this section left them as they were.
    for path in COMMITTED:
        if not run.check(path in committed_before, f"{title}: {path.relative_to(REPO)} missing"):
            continue
        data = committed_before[path]
        run.check(
            mf.serialize(json.loads(data.decode("utf-8"))) == data,
            f"{title}: {path.relative_to(REPO)} is not in canonical serialization",
        )
        run.check(
            path.read_bytes() == data, f"{title}: {path.relative_to(REPO)} changed during the test"
        )


def main() -> None:
    run = Run()
    check_fields(run)
    property_23_greedy_tie_break(run)
    property_24_serialization_no_clobber(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
