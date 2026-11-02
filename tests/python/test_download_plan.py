"""Tests for tools/download.py and tools/checkpoint.py: the download plan (Requirement 5).

The expected plan for each presence state is derived here from Requirement 5,
independently of `plan`'s code. `main()` runs named sections; later tasks add
the token and fake-session sections to the same list.
"""

from __future__ import annotations

import hashlib
import io
import itertools
import json
import os
import string
import sys
import tempfile
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

import requests
from harness import PBT, Run, driver_name
from hypothesis import example, given, settings
from hypothesis import strategies as st
from urllib3.exceptions import MaxRetryError, NewConnectionError, ReadTimeoutError

from tools import download
from tools.checkpoint import (
    CHECKPOINT_DIR,
    CHECKPOINT_FILES,
    MIRROR_REPO,
    PRIMARY_REPO,
    REPO_ROOT,
    Lock,
    LockError,
    load_lock,
)
from tools.download import (
    NOTE_NOT_IN_LOCK,
    TOKEN_FILE,
    Download,
    LockInvalid,
    Refuse,
    Skip,
    plan,
    read_token,
    redact,
)

PRIMARY_REVISION = "1" * 40
MIRROR_REVISION = "2" * 40

# Presence states of one Checkpoint file.
MISSING = "missing"
PRIMARY_ONLY = "primary-only"
MIRROR_ONLY = "mirror-only"
BOTH = "both"
NEITHER = "neither"
TWO_SOURCE_STATES = (MISSING, PRIMARY_ONLY, MIRROR_ONLY, BOTH, NEITHER)
MIRROR_LOCK_STATES = (MISSING, MIRROR_ONLY, NEITHER)


def digest(label: str, name: str) -> str:
    return hashlib.sha256(f"{label}:{name}".encode()).hexdigest()


def source_entry(role: str, hashes: dict[str, str]) -> dict:
    repo, revision = (PRIMARY_REPO, PRIMARY_REVISION)
    if role == "mirror":
        repo, revision = (MIRROR_REPO, MIRROR_REVISION)
    return {"repo_id": repo, "role": role, "revision": revision, "sha256": dict(hashes)}


def lock_data(*entries: dict) -> dict:
    return {"files": list(CHECKPOINT_FILES), "sources": list(entries)}


def lock_hashes(state: tuple[str, ...]) -> tuple[dict[str, str], dict[str, str]]:
    """Primary and mirror hashes for a state: equal for `both` files, distinct otherwise."""
    primary: dict[str, str] = {}
    mirror: dict[str, str] = {}
    for name, file_state in zip(CHECKPOINT_FILES, state, strict=True):
        if file_state == BOTH:
            primary[name] = mirror[name] = digest("shared", name)
        else:
            primary[name] = digest("primary", name)
            mirror[name] = digest("mirror", name)
    return primary, mirror


def present_hashes(
    state: tuple[str, ...], primary: dict[str, str], mirror: dict[str, str], omit: bool
) -> dict[str, str | None]:
    """The `present` argument: a hash per present file; missing ones None or omitted."""
    present: dict[str, str | None] = {}
    for name, file_state in zip(CHECKPOINT_FILES, state, strict=True):
        if file_state == MISSING:
            if not omit:
                present[name] = None
        elif file_state in (PRIMARY_ONLY, BOTH):
            present[name] = primary[name]
        elif file_state == MIRROR_ONLY:
            present[name] = mirror[name]
        else:
            present[name] = digest("neither", name)
    return present


def expected_plan(state: tuple[str, ...], primary_locked: bool) -> tuple:
    """The model of Requirement 5 criteria 1, 2, 6, 9 and 11 for one state.

    Returns ("skip",), ("refuse", offending file names) or
    ("download", missing names, source roles in order, notes).
    """
    present = {n: s for n, s in zip(CHECKPOINT_FILES, state, strict=True) if s != MISSING}
    missing = tuple(n for n in CHECKPOINT_FILES if n not in present)
    unknown = [n for n, s in present.items() if s == NEITHER]
    if unknown:
        return ("refuse", unknown)  # criterion 6, first case
    roles = ["primary", "mirror"] if primary_locked else ["mirror"]
    accepts = {"primary": (PRIMARY_ONLY, BOTH), "mirror": (MIRROR_ONLY, BOTH)}
    common = [r for r in roles if all(s in accepts[r] for s in present.values())]
    if not common:
        # criterion 6, second case: the files that some locked source disagrees with
        split = [n for n, s in present.items() if s != BOTH]
        return ("refuse", split)
    if not missing:
        return ("skip",)  # criterion 1
    notes = () if primary_locked else (NOTE_NOT_IN_LOCK,)  # criterion 11
    return ("download", missing, tuple(common), notes)  # criteria 2 and 9


IO_EVENT_PREFIXES = ("open", "os.", "socket.", "subprocess.", "shutil.", "urllib.", "http.")
_audit_events: list[str] | None = None


def _audit(event: str, _args: tuple) -> None:
    if _audit_events is not None and event.startswith(IO_EVENT_PREFIXES):
        _audit_events.append(event)


sys.addaudithook(_audit)


@contextmanager
def record_io() -> Iterator[list[str]]:
    """Collect the I/O audit events raised inside the block."""
    global _audit_events
    events: list[str] = []
    _audit_events = events
    try:
        yield events
    finally:
        _audit_events = None


def check_state(
    run: Run, lock: Lock, state: tuple[str, ...], primary: dict, mirror: dict, omit: bool
) -> bool:
    primary_locked = len(lock.sources) == 2
    present = present_hashes(state, primary, mirror, omit)
    with record_io() as events:
        result = plan(present, lock)
    where = f"state {state} omit={omit}"
    ok = run.check(not events, f"{where}: plan performed I/O: {events[:5]}")
    want = expected_plan(state, primary_locked)
    if want[0] == "skip":
        return run.check(result == Skip(), f"{where}: expected Skip, got {result!r}") and ok
    if want[0] == "download":
        _, missing, roles, notes = want
        by_role = {s.role: s for s in lock.sources}
        expected = Download(
            missing=missing, sources_in_order=tuple(by_role[r] for r in roles), notes=notes
        )
        good = run.check(result == expected, f"{where}: expected {expected!r}, got {result!r}")
        return good and ok
    if not run.check(isinstance(result, Refuse), f"{where}: expected Refuse, got {result!r}"):
        return False
    text = "\n".join(result.lines)
    for name in want[1]:
        needed = [name, present[name]] + [s.sha256[name] for s in lock.sources]
        absent = [item for item in needed if item not in text]
        ok = run.check(not absent, f"{where}: refuse lines lack {absent} for {name}") and ok
    if not primary_locked:
        ok = run.check(PRIMARY_REPO not in text, f"{where}: refuse lines name the primary") and ok
    return ok


# Feature: m1-toolchain-conversion, Property 19: The download plan follows the lock
def property_19_plan_follows_the_lock(run: Run) -> None:
    """Exhaustive: 5^6 states with both sources locked, 3^6 with the mirror only."""
    with record_io() as events, open(__file__, "rb"):
        pass
    run.check("open" in events, f"I/O recorder saw no open event: {events}")
    for shape, states in (("two-source", TWO_SOURCE_STATES), ("mirror-only", MIRROR_LOCK_STATES)):
        count = 0
        failed = 0
        for state in itertools.product(states, repeat=len(CHECKPOINT_FILES)):
            primary, mirror = lock_hashes(state)
            entries = [source_entry("mirror", mirror)]
            if shape == "two-source":
                entries.insert(0, source_entry("primary", primary))
            lock = load_lock(lock_data(*entries))
            for omit in (False, True):
                if not check_state(run, lock, state, primary, mirror, omit):
                    failed += 1
            count += 1
            if failed >= 20:
                run.check(False, f"{shape}: stopping after {failed} failing states")
                break
        expected_count = len(states) ** len(CHECKPOINT_FILES)
        run.check(count == expected_count, f"{shape}: enumerated {count} of {expected_count}")
        if failed == 0:
            print(f"ok Property 19 {shape} lock: {count} states", flush=True)


def lock_shapes(run: Run) -> None:
    """`load_lock` accepts both lock shapes and rejects the malformed ones (criterion 12)."""
    primary = {n: digest("primary", n) for n in CHECKPOINT_FILES}
    mirror = {n: digest("mirror", n) for n in CHECKPOINT_FILES}
    p, m = source_entry("primary", primary), source_entry("mirror", mirror)
    good = {"two-source": lock_data(p, m), "mirror-only": lock_data(m)}
    with tempfile.TemporaryDirectory() as tmp:
        for label, data in good.items():
            path = Path(tmp) / f"{label}.json"
            path.write_text(json.dumps(data), encoding="utf-8")
            for form, arg in (("dict", data), ("path", path), ("str", str(path))):
                try:
                    lock = load_lock(arg)
                except LockError as exc:
                    run.check(False, f"load_lock rejected {label} lock as {form}: {exc}")
                    continue
                roles = [s.role for s in lock.sources]
                want = ["primary", "mirror"] if label == "two-source" else ["mirror"]
                run.check(roles == want, f"{label} as {form}: roles {roles}, expected {want}")
                run.check(load_lock(lock) is lock, f"{label}: load_lock(Lock) is not identity")
    bad = {
        "no mirror (primary only)": lock_data(p),
        "no sources": lock_data(),
        "two mirrors": lock_data(m, m),
        "two primaries": lock_data(p, p, m),
        "primary after mirror": lock_data(m, p),
    }
    for label, data in bad.items():
        try:
            load_lock(data)
            run.check(False, f"load_lock accepted lock with {label}")
        except LockError:
            pass
        result = plan(dict.fromkeys(CHECKPOINT_FILES), data)
        run.check(isinstance(result, LockInvalid), f"plan on {label}: got {result!r}")
    print("ok load_lock accepts both shapes and rejects malformed locks", flush=True)


# ---------------------------------------------------------------------------
# Property 20: token precedence and redaction (Requirement 5 criteria 2 and 8).

# str.strip() whitespace: ASCII, the Unicode separators, and \x1c-\x1f / \x85.
WHITESPACE = " \t\n\r\x0b\x0c\x1c\x1f\x85\xa0\u2003\u2028\u3000"
TOKEN_CORE = st.text(
    st.characters(codec="utf-8", exclude_categories=("Cs",)).filter(lambda c: not c.isspace()),
    min_size=1,
    max_size=20,
)
# One token source: absent, empty, whitespace-only, or a token with optional padding.
TOKEN_VALUE = st.one_of(
    st.just(("absent",)),
    st.just(("empty",)),
    st.text(WHITESPACE, min_size=1, max_size=6).map(lambda ws: ("blank", ws)),
    st.tuples(st.text(WHITESPACE, max_size=3), TOKEN_CORE, st.text(WHITESPACE, max_size=3)).map(
        lambda t: ("token", *t)
    ),
)


def token_text(form: tuple) -> str | None:
    """The raw source value for a form; None means absent."""
    return {"absent": None, "empty": ""}.get(form[0], "".join(form[1:]))


def property_20_read_token(run: Run) -> None:
    """`read_token`: non-blank env first, then non-blank file, else none (criterion 2)."""

    @PBT
    @given(env_form=TOKEN_VALUE, file_form=TOKEN_VALUE, other=st.booleans())
    def prop(env_form: tuple, file_form: tuple, other: bool) -> None:
        # The model: a form is a token only in the "token" case, and then it is the core.
        if env_form[0] == "token":
            want = env_form[2]
        elif file_form[0] == "token":
            want = file_form[2]
        else:
            want = None
        env = {"HF_TOKEN_OTHER": "decoy", "HOME": "/nowhere"} if other else {}
        if (value := token_text(env_form)) is not None:
            env["HF_TOKEN"] = value
        with tempfile.TemporaryDirectory() as root:
            if (value := token_text(file_form)) is not None:
                (Path(root) / TOKEN_FILE).write_bytes(value.encode("utf-8"))
            got = read_token(env, root)
        assert got == want, f"env={env_form!r} file={file_form!r}: got {got!r}, want {want!r}"

    run.property(prop, "Property 20 read_token precedence")


TOKEN_ANY = st.one_of(st.text("ab*#", min_size=1, max_size=6), st.text(min_size=1, max_size=12))
PIECE = st.one_of(st.text("ab*#", max_size=6), st.text(max_size=12))
ALL_MASK_CHARS = "*#?~xX"


def property_20_redact(run: Run) -> None:
    """`redact` leaves no occurrence of the token, however often it appears (criterion 8)."""

    @PBT
    @given(token=TOKEN_ANY, pieces=st.lists(PIECE, min_size=1, max_size=7))
    @example(token=ALL_MASK_CHARS, pieces=["x", "*", "X", ""])
    @example(token="a", pieces=["a", "aa", ""])
    def prop(token: str, pieces: list[str]) -> None:
        message = token.join(pieces)  # len(pieces) - 1 occurrences, plus any the pieces form
        out = redact(message, token)
        assert token not in out, f"token {token!r} survives in {out!r}"
        if token not in message:
            assert out == message, f"message without token changed: {message!r} -> {out!r}"
        if "*" not in token:
            want = message.replace(token, "***")
            assert out == want, f"mask is not ***: {out!r}, want {want!r}"

    run.property(prop, "Property 20 redact removes every occurrence")
    for none in (None, ""):
        run.check(redact("a b", none) == "a b", f"redact with token {none!r} changed the text")


@contextmanager
def capture_fds() -> Iterator[dict[str, bytes]]:
    """Capture file descriptors 1 and 2 (so library writes are caught too)."""
    sys.stdout.flush()
    sys.stderr.flush()
    saved = os.dup(1), os.dup(2)
    captured: dict[str, bytes] = {}
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        os.dup2(out.fileno(), 1)
        os.dup2(err.fileno(), 2)
        try:
            yield captured
        finally:
            sys.stdout.flush()
            sys.stderr.flush()
            os.dup2(saved[0], 1)
            os.dup2(saved[1], 2)
            os.close(saved[0])
            os.close(saved[1])
            out.seek(0)
            err.seek(0)
            captured["stdout"] = out.read()
            captured["stderr"] = err.read()


def served_content(repo: str, name: str, shared: frozenset[str] = frozenset()) -> bytes:
    """What a source serves for a file; files in `shared` are the same on both sources."""
    origin = "both sources" if name in shared else repo
    return f"fake {name} from {origin}\n".encode()


# The file that `corrupt` serves wrongly and `stall` stops in the middle of: the
# last one, so the earlier files are complete in the temporary directory by then.
DAMAGED_FILE = CHECKPOINT_FILES[-1]


class StallingRaw:
    """A urllib3-like body that sends half the data, then times out on read."""

    def __init__(self, data: bytes, url: str) -> None:
        self.data = data
        self.url = url

    def stream(self, chunk_size: int, decode_content: bool = True) -> Iterator[bytes]:
        yield self.data[: len(self.data) // 2]
        raise ReadTimeoutError(None, self.url, "Read timed out. (fake)")

    def close(self) -> None:
        pass


class EchoSession:
    """A fake HTTP session whose failures echo the request headers back.

    `behaviour` maps "primary" and "mirror" to one of: `ok` (serve content
    matching the lock), `raise` (unclassified RuntimeError), `connection`
    (requests ConnectionError wrapping urllib3's MaxRetryError, as requests
    raises it), `timeout` (requests ReadTimeout from `get`), `stall` (the
    body of DAMAGED_FILE stops halfway with a read timeout), `corrupt`
    (DAMAGED_FILE arrives complete with wrong bytes), or
    `http-<status>[-<X-Error-Code>]`. Every error carries the Authorization
    header in its text. `shared` names the files both sources serve alike.
    """

    def __init__(self, behaviour: dict[str, str], shared: frozenset[str] = frozenset()) -> None:
        self.behaviour = behaviour
        self.shared = shared
        self.calls: list[tuple[str, str, str | None]] = []  # (role, url, authorization)

    def get(self, url: str, *, stream: bool, timeout, headers: dict) -> requests.Response:
        role = "primary" if f"/{PRIMARY_REPO}/" in url else "mirror"
        auth = headers.get("authorization")
        self.calls.append((role, url, auth))
        echo = f"request headers {headers!r}, authorization {auth}"
        mode = self.behaviour[role]
        name = url.rsplit("/", 1)[1]
        if mode == "raise":
            raise RuntimeError(f"fake failure; {echo}")
        if mode == "connection":
            cause = NewConnectionError(None, f"fake connection refused; {echo}")
            raise requests.exceptions.ConnectionError(
                MaxRetryError(None, url, reason=cause),
                request=requests.Request("GET", url).prepare(),
            )
        if mode == "timeout":
            raise requests.exceptions.ReadTimeout(f"fake read timeout; {echo}")
        response = requests.Response()
        response.url = url
        if mode in ("ok", "stall", "corrupt"):
            repo = PRIMARY_REPO if role == "primary" else MIRROR_REPO
            body = served_content(repo, name, self.shared)
            response.status_code = 200
            response.raw = io.BytesIO(body)
            if name == DAMAGED_FILE and mode == "stall":
                response.raw = StallingRaw(body, url)
            if name == DAMAGED_FILE and mode == "corrupt":
                response.raw = io.BytesIO(b"corrupted " + body)
            return response
        _, status, *code = mode.split("-", 2)
        response.status_code = int(status)
        response.reason = f"Denied ({auth})"
        response.headers["Content-Type"] = "application/json"
        response.headers["X-Error-Message"] = f"denied; {echo}"
        if code:
            response.headers["X-Error-Code"] = code[0]
        response._content = json.dumps({"error": f"body; {echo}"}).encode()
        return response


# (primary behaviour, mirror behaviour, exit status); the mirror never gets the token.
ECHO_CASES = (
    ("raise", "ok", 1),
    ("connection", "ok", 0),
    ("http-401", "ok", 0),
    ("http-403-GatedRepo", "ok", 0),
    ("http-500", "connection", 1),
    ("http-404-RepoNotFound", "raise", 1),
)
TOKEN_SAFE = st.text(string.ascii_letters + string.digits + "_-." + ALL_MASK_CHARS, min_size=16)


def echo_lock(
    shared: frozenset[str] = frozenset(), roles: tuple[str, ...] = ("primary", "mirror")
) -> dict:
    """A lock whose hashes match what EchoSession serves in `ok` mode."""

    def hashes(repo: str) -> dict[str, str]:
        return {
            n: hashlib.sha256(served_content(repo, n, shared)).hexdigest() for n in CHECKPOINT_FILES
        }

    repos = {"primary": PRIMARY_REPO, "mirror": MIRROR_REPO}
    return lock_data(*(source_entry(role, hashes(repos[role])) for role in roles))


def property_20_no_token_in_output(run: Run) -> None:
    """`main` with a header-echoing fake session: the token is in no output and no file."""

    @settings(PBT, max_examples=36)
    @given(
        core=TOKEN_SAFE.map(lambda s: "hf_" + s[:40]),
        where=st.sampled_from(("env", "file", "file, blank env")),
        case=st.sampled_from(ECHO_CASES),
    )
    @example(core="hf_" + ALL_MASK_CHARS * 4, where="env", case=ECHO_CASES[0])
    def prop(core: str, where: str, case: tuple[str, str, int]) -> None:
        primary_mode, mirror_mode, want_status = case
        needle = core.encode()
        session = EchoSession({"primary": primary_mode, "mirror": mirror_mode})
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            models, root = tmp_path / "models", tmp_path / "root"
            models.mkdir()
            root.mkdir()
            lock_path = tmp_path / "checkpoint-lock.json"
            lock_path.write_text(json.dumps(echo_lock()), encoding="utf-8")
            env = {"HF_TOKEN": core} if where == "env" else {}
            if where != "env":
                (root / TOKEN_FILE).write_text(core + "\n", encoding="utf-8")
                if "blank" in where:
                    env["HF_TOKEN"] = " \t"
            token_file = root / TOKEN_FILE
            with capture_fds() as output:
                status = download.main(
                    models_dir=models,
                    lock_path=lock_path,
                    session_factory=lambda: session,
                    env=env,
                    repo_root=root,
                )
            where_text = f"{where} {case} token={core!r}"
            stdout = output["stdout"].decode("utf-8", "replace")
            assert status == want_status, f"{where_text}: exit {status}, stdout:\n{stdout}"
            # The token really was sent to the primary, and only there, so the echo is live.
            sent = [role for role, _, auth in session.calls if auth and core in auth]
            assert sent == ["primary"], f"{where_text}: token sent to {sent}"
            for stream, data in output.items():
                assert needle not in data, f"{where_text}: token in {stream}:\n{stdout}"
            written = [p for p in tmp_path.rglob("*") if p.is_file() and p != token_file]
            leaks = [str(p) for p in written if needle in p.read_bytes()]
            assert not leaks, f"{where_text}: token in files {leaks}"
            leftovers = sorted(p.name for p in models.glob(".download-*"))
            assert not leftovers, f"{where_text}: temporary directories left: {leftovers}"
            checkpoint = models / CHECKPOINT_DIR.name
            if want_status == 0:
                done = f"DOWNLOAD: done (source: {MIRROR_REPO})"
                assert done in stdout, f"{where_text}: no done line:\n{stdout}"
                for name in CHECKPOINT_FILES:
                    body = (checkpoint / name).read_bytes()
                    assert body == served_content(MIRROR_REPO, name), f"{where_text}: {name}"
            if primary_mode == "raise":
                assert "DOWNLOAD: error: RuntimeError: fake failure" in stdout, stdout
                # The echoed header was printed, so the token was masked, not dropped.
                assert "authorization Bearer " in stdout, f"{where_text}: no echo:\n{stdout}"

    run.property(prop, "Property 20 token kept out of output and files")


# ---------------------------------------------------------------------------
# `main()` with a fake session (Requirement 5 criteria 3, 4, 5, 7, 9, 10, 11).

CASE_TOKEN = "hf_fakeCaseToken0123456789"
REPO_OF = {"primary": PRIMARY_REPO, "mirror": MIRROR_REPO}
REVISION_OF = {"primary": PRIMARY_REVISION, "mirror": MIRROR_REVISION}
UNAVAILABLE = "DOWNLOAD: primary source unavailable:"
ERROR = "DOWNLOAD: error:"
# Left by "earlier interrupted runs"; every case plants them and expects them gone.
LEFTOVERS = (".download-4242/hf-cache/blob", ".download-4243/0/model.safetensors")


def done_line(role: str) -> str:
    return f"DOWNLOAD: done (source: {REPO_OF[role]})"


def failed_line(role: str, reason: str) -> str:
    return f"{ERROR} {REPO_OF[role]}: {reason}"


@dataclass
class MainRun:
    status: int
    lines: list[str]
    calls: list[tuple[str, str, str | None]]

    def requested(self, role: str) -> list[str]:
        return [url.rsplit("/", 1)[1] for r, url, _ in self.calls if r == role]

    def starting(self, prefix: str) -> list[str]:
        return [line for line in self.lines if line.startswith(prefix)]


def run_main(
    run: Run,
    label: str,
    behaviour: dict[str, str],
    *,
    roles: tuple[str, ...] = ("primary", "mirror"),
    token: bool = True,
    present: dict[str, str] | None = None,
    shared: frozenset[str] = frozenset(),
) -> MainRun:
    """Run `download.main` in a temp models dir and check the invariants every run keeps.

    `present` maps a Checkpoint file to the source whose content is placed in
    the temp checkpoint dir before the run ("primary", "mirror"; a file in
    `shared` matches both). Invariants: leftovers removed, no `.download-*`
    left, present files unmodified, the checkpoint dir holds only the present
    files after a failure and every file, complete, from the done source after
    a success; URLs carry the locked revision; the token goes to the primary
    only and appears in no output.
    """
    present = present or {}
    session = EchoSession(behaviour, shared)
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp)
        models, root = tmp_path / "models", tmp_path / "root"
        checkpoint = models / CHECKPOINT_DIR.name
        root.mkdir()
        checkpoint.mkdir(parents=True)
        for leftover in LEFTOVERS:
            (models / leftover).parent.mkdir(parents=True, exist_ok=True)
            (models / leftover).write_bytes(b"partial")
        (models / ".download-stale-file").write_bytes(b"partial")
        before: dict[str, bytes] = {}
        for name, role in present.items():
            before[name] = served_content(REPO_OF[role], name, shared)
            (checkpoint / name).write_bytes(before[name])
        lock_path = tmp_path / "checkpoint-lock.json"
        lock_path.write_text(json.dumps(echo_lock(shared, roles)), encoding="utf-8")
        env = {"HF_TOKEN": CASE_TOKEN} if token else {}
        with capture_fds() as output:
            status = download.main(
                models_dir=models,
                lock_path=lock_path,
                session_factory=lambda: session,
                env=env,
                repo_root=root,
            )
        stdout = output["stdout"].decode("utf-8", "replace")
        result = MainRun(status, stdout.splitlines(), session.calls)
        where = f"{label}: "
        dump = f"\nstdout:\n{stdout}stderr:\n{output['stderr'].decode('utf-8', 'replace')}"
        left = sorted(p.name for p in models.iterdir() if p.name.startswith(".download-"))
        run.check(not left, f"{where}temporary entries left: {left}{dump}")
        for name, data in before.items():
            same = (checkpoint / name).read_bytes() == data
            run.check(same, f"{where}present file {name} was modified")
        after = {p.name: p.read_bytes() for p in checkpoint.iterdir()}
        if status == 0 and result.lines[-1:] == [done_line("primary")]:
            source = "primary"
        elif status == 0 and result.lines[-1:] == [done_line("mirror")]:
            source = "mirror"
        else:
            source = None
            run.check(status != 0, f"{where}exit 0 without a done line{dump}")
        if source is None:
            extra = sorted(set(after) - set(before))
            run.check(not extra, f"{where}files added to the checkpoint dir: {extra}")
        else:
            want = {n: served_content(REPO_OF[source], n, shared) for n in CHECKPOINT_FILES}
            want.update(before)
            run.check(after == want, f"{where}checkpoint dir after done: {sorted(after)}")
        for role, url, auth in session.calls:
            run.check(f"/resolve/{REVISION_OF[role]}/" in url, f"{where}unlocked revision: {url}")
            want_auth = f"Bearer {CASE_TOKEN}" if role == "primary" else None
            run.check(auth == want_auth, f"{where}{role} got authorization {auth!r}")
        for stream, data in output.items():
            run.check(CASE_TOKEN.encode() not in data, f"{where}token in {stream}{dump}")
        if not run.check(bool(result.lines), f"{where}no output{dump}"):
            result.lines.append("")
        return result


def expect(run: Run, label: str, result: MainRun, cond: bool, what: str) -> bool:
    return run.check(cond, f"{label}: {what}\nstdout:\n" + "\n".join(result.lines))


# (primary behaviour, token, reason printed); the mirror then serves the files.
FALLBACKS = (
    ("http-403-GatedRepo", True, download.REASON_DENIED),
    ("http-401", True, download.REASON_REJECTED),
    ("http-401-GatedRepo", True, download.REASON_REJECTED),
    ("http-404-RepoNotFound", True, download.REASON_NOT_FOUND),
    ("timeout", True, download.REASON_NO_DATA),
    ("stall", True, download.REASON_NO_DATA),
    ("connection", True, "network error (huggingface.co): NewConnectionError"),
    ("http-500", True, "HTTP 500"),
    ("ok", False, download.REASON_NO_TOKEN),  # the primary is never asked
)
# (primary behaviour, mirror behaviour, token, primary reason, mirror reason).
BOTH_FAIL = (
    ("http-403-GatedRepo", "timeout", True, download.REASON_DENIED, download.REASON_NO_DATA),
    ("connection", "http-500", True, "network error (huggingface.co): NewConnectionError",
     "HTTP 500"),
    ("ok", "connection", False, download.REASON_NO_TOKEN,
     "network error (huggingface.co): NewConnectionError"),
    ("http-401", "stall", True, download.REASON_REJECTED, download.REASON_NO_DATA),
)  # fmt: skip
MIRROR_FAILURES = (
    ("timeout", download.REASON_NO_DATA),
    ("stall", download.REASON_NO_DATA),
    ("connection", "network error (huggingface.co): NewConnectionError"),
    ("http-500", "HTTP 500"),
    ("http-404-RepoNotFound", download.REASON_NOT_FOUND),
)
SHARED_NAME = CHECKPOINT_FILES[0]
SHARED = frozenset({SHARED_NAME})


def two_source_cases(run: Run) -> None:
    """Fallback to the mirror, both failing, and a hash mismatch (criteria 3, 4, 7, 10)."""
    ok = True
    result = run_main(run, "primary ok", {"primary": "ok", "mirror": "ok"})
    ok &= expect(run, "primary ok", result, result.lines[-1] == done_line("primary"), "not done")
    ok &= expect(run, "primary ok", result, not result.requested("mirror"), "mirror asked")
    ok &= expect(run, "primary ok", result, not result.starting(UNAVAILABLE), "unavailable line")
    ok &= expect(run, "primary ok", result, result.requested("primary") == list(CHECKPOINT_FILES),
                 f"primary asked for {result.requested('primary')}")  # fmt: skip

    for mode, token, reason in FALLBACKS:
        label = f"fallback, primary {mode}, token {token}"
        result = run_main(
            run, label, {"primary": mode, "mirror": "ok"}, token=token,
            present={SHARED_NAME: "primary"}, shared=SHARED,
        )  # fmt: skip
        missing = list(CHECKPOINT_FILES[1:])
        checks = [
            (result.status == 0, f"exit {result.status}"),
            (result.lines[-1] == done_line("mirror"), "last line is not done (mirror)"),
            (result.starting(UNAVAILABLE) == [f"{UNAVAILABLE} {reason}"],
             f"unavailable lines {result.starting(UNAVAILABLE)}"),
            (not result.starting(ERROR), "error line printed"),
            (result.requested("mirror") == missing,
             f"mirror asked for {result.requested('mirror')}"),
            ((not token) == (not result.requested("primary")),
             f"primary asked for {result.requested('primary')}"),
        ]  # fmt: skip
        for cond, what in checks:
            ok &= expect(run, label, result, cond, what)

    for primary_mode, mirror_mode, token, primary_reason, mirror_reason in BOTH_FAIL:
        label = f"both fail, primary {primary_mode} token {token}, mirror {mirror_mode}"
        result = run_main(
            run, label, {"primary": primary_mode, "mirror": mirror_mode}, token=token,
            present={SHARED_NAME: "mirror"}, shared=SHARED,
        )  # fmt: skip
        errors = [failed_line("primary", primary_reason), failed_line("mirror", mirror_reason)]
        checks = [
            (result.status == 1, f"exit {result.status}"),
            (result.starting(ERROR) == errors, f"error lines {result.starting(ERROR)}"),
            (result.lines[-2:] == errors, "the error lines are not the last two"),
            (result.starting(UNAVAILABLE) == [f"{UNAVAILABLE} {primary_reason}"],
             f"unavailable lines {result.starting(UNAVAILABLE)}"),
            (bool(result.requested("mirror")), "mirror not asked"),
        ]  # fmt: skip
        for cond, what in checks:
            ok &= expect(run, label, result, cond, what)

    label = "hash mismatch from the primary"
    result = run_main(run, label, {"primary": "corrupt", "mirror": "ok"})
    body = served_content(PRIMARY_REPO, DAMAGED_FILE)
    expected = hashlib.sha256(body).hexdigest()
    actual = hashlib.sha256(b"corrupted " + body).hexdigest()
    mismatch = f"{ERROR} {DAMAGED_FILE} expected {expected} actual {actual}"
    checks = [
        (result.status == 1, f"exit {result.status}"),
        (result.lines[-1] == mismatch, f"last line is not {mismatch!r}"),
        (result.starting(ERROR) == [mismatch], f"error lines {result.starting(ERROR)}"),
        (not result.requested("mirror"), "the mirror was tried after a hash mismatch"),
        (not result.starting(UNAVAILABLE), "unavailable line after a hash mismatch"),
        (result.requested("primary") == list(CHECKPOINT_FILES), "primary not asked for all"),
    ]
    for cond, what in checks:
        ok &= expect(run, label, result, cond, what)
    if ok:
        print("ok two-source lock: fallback, both failing, hash mismatch", flush=True)


def pinned_source_cases(run: Run) -> None:
    """Present files that match one source pin the download to it (criterion 9)."""
    ok = True
    missing = list(CHECKPOINT_FILES[1:])
    # (present from, behaviour, token, expected outcome: done role or error reason)
    cases = (
        ("primary", {"primary": "ok", "mirror": "ok"}, True, "done"),
        ("primary", {"primary": "http-500", "mirror": "ok"}, True, "HTTP 500"),
        ("primary", {"primary": "http-403-GatedRepo", "mirror": "ok"}, True,
         download.REASON_DENIED),
        ("primary", {"primary": "timeout", "mirror": "ok"}, True, download.REASON_NO_DATA),
        ("primary", {"primary": "ok", "mirror": "ok"}, False, download.REASON_NO_TOKEN),
        ("mirror", {"primary": "ok", "mirror": "ok"}, True, "done"),
        ("mirror", {"primary": "ok", "mirror": "connection"}, True,
         "network error (huggingface.co): NewConnectionError"),
        ("mirror", {"primary": "ok", "mirror": "stall"}, False, download.REASON_NO_DATA),
    )  # fmt: skip
    for pinned, behaviour, token, outcome in cases:
        other = "mirror" if pinned == "primary" else "primary"
        label = f"pinned to {pinned}, {behaviour[pinned]}, token {token}"
        result = run_main(run, label, behaviour, token=token, present={SHARED_NAME: pinned})
        asked = result.requested(pinned)
        checks = [
            (not result.requested(other), f"{other} asked for {result.requested(other)}"),
            (not result.starting(UNAVAILABLE), f"unavailable lines {result.starting(UNAVAILABLE)}"),
        ]
        if outcome == "done":
            checks += [
                (result.status == 0, f"exit {result.status}"),
                (result.lines[-1] == done_line(pinned), "last line is not done"),
                (asked == missing, f"{pinned} asked for {asked}"),
            ]
        else:
            line = failed_line(pinned, outcome)
            checks += [
                (result.status == 1, f"exit {result.status}"),
                (result.starting(ERROR) == [line], f"error lines {result.starting(ERROR)}"),
                (result.lines[-1] == line, f"last line is not {line!r}"),
                ((outcome == download.REASON_NO_TOKEN) == (not asked), f"asked for {asked}"),
            ]
        for cond, what in checks:
            ok &= expect(run, label, result, cond, what)
    if ok:
        print("ok pinned single source: no fallback, one error line", flush=True)


def mirror_only_cases(run: Run) -> None:
    """A lock without the primary: never ask it, say so, one error line (criterion 11)."""
    ok = True
    note = f"{UNAVAILABLE} {NOTE_NOT_IN_LOCK}"
    runs = [("ok", None, {}), ("ok", None, {SHARED_NAME: "mirror"})]
    runs += [(mode, reason, {}) for mode, reason in MIRROR_FAILURES]
    runs += [("timeout", download.REASON_NO_DATA, {SHARED_NAME: "mirror"})]
    for mode, reason, present in runs:
        for token in (True, False):
            label = f"mirror-only lock, mirror {mode}, token {token}, present {sorted(present)}"
            result = run_main(
                run, label, {"primary": "ok", "mirror": mode},
                roles=("mirror",), token=token, present=present,
            )  # fmt: skip
            checks = [
                (not result.requested("primary"), f"primary asked: {result.requested('primary')}"),
                (all(PRIMARY_REPO not in url for _, url, _ in result.calls), "primary URL built"),
                (result.starting(UNAVAILABLE) == [note],
                 f"unavailable lines {result.starting(UNAVAILABLE)}"),
            ]  # fmt: skip
            if reason is None:
                checks += [
                    (result.status == 0, f"exit {result.status}"),
                    (result.lines[-1] == done_line("mirror"), "last line is not done"),
                    (not result.starting(ERROR), "error line printed"),
                ]
            else:
                line = failed_line("mirror", reason)
                checks += [
                    (result.status == 1, f"exit {result.status}"),
                    (result.starting(ERROR) == [line], f"error lines {result.starting(ERROR)}"),
                    (result.lines[-1] == line, f"last line is not {line!r}"),
                ]
            for cond, what in checks:
                ok &= expect(run, label, result, cond, what)
    label = "mirror-only lock, hash mismatch"
    result = run_main(run, label, {"primary": "ok", "mirror": "corrupt"}, roles=("mirror",))
    body = served_content(MIRROR_REPO, DAMAGED_FILE)
    mismatch = (
        f"{ERROR} {DAMAGED_FILE} expected {hashlib.sha256(body).hexdigest()}"
        f" actual {hashlib.sha256(b'corrupted ' + body).hexdigest()}"
    )
    ok &= expect(run, label, result, result.status == 1, f"exit {result.status}")
    ok &= expect(run, label, result, result.starting(ERROR) == [mismatch], "mismatch line")
    if ok:
        print("ok mirror-only lock: primary never asked, one error line", flush=True)


def models_snapshot() -> list[tuple[str, int, int]]:
    """Names, sizes and mtimes under the real `models/` (not recursing into the 2.4 GB)."""
    models = REPO_ROOT / "models"
    if not models.is_dir():
        return []
    entries = [models, *models.iterdir()]
    checkpoint = models / CHECKPOINT_DIR.name
    if checkpoint.is_dir():
        entries += list(checkpoint.iterdir())
    return sorted((str(p), p.stat().st_size, p.stat().st_mtime_ns) for p in entries)


def fake_session_main(run: Run) -> None:
    """All `main()` cases run in temp dirs; the real `models/` stays as it was."""
    snapshot = models_snapshot()
    two_source_cases(run)
    pinned_source_cases(run)
    mirror_only_cases(run)
    run.check(models_snapshot() == snapshot, "the real models/ changed during the cases")


SECTIONS: list[tuple[str, Callable[[Run], None]]] = [
    ("lock shapes", lock_shapes),
    ("Property 19: The download plan follows the lock", property_19_plan_follows_the_lock),
    ("Property 20: read_token precedence", property_20_read_token),
    ("Property 20: redact", property_20_redact),
    ("Property 20: token kept out of output", property_20_no_token_in_output),
    ("main() with a fake session", fake_session_main),
]


def main() -> None:
    run = Run()
    for title, section in SECTIONS:
        print(f"== {title}", flush=True)
        section(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
