"""Streamer property tests for the M8 streaming/TUI milestone (task 2.4).

These drive `build/streamer-harness` (tests/cobol/streamer-harness.cob), a thin
COBOL probe that reads one case on standard input, sets the EXTERNAL UI-STATE
(Output_Mode + Wrap_Width), replays a token splitting through
`ST-BEGIN`/`ST-FEED`/`ST-END`, and emits exactly the bytes the Streamer rendered
on standard output so this test can inspect them raw. The harness links only the
Streamer object, the Output_Router object, and the M2 platform wrapper
(PF-FLUSH), no BLAS and no model, so each run is a cheap subprocess.

Five properties, each a `@given` function run through `Run.property`; `main`
runs them in order and ends with a single `Run.finish`, printing
`STREAMER-PROPS TESTS: all passed` on success (exit 0).

Property 1 (UTF-8 holdover): for any valid-UTF-8 byte stream split into tokens at
arbitrary byte boundaries (including mid-character), the Plain_Mode output
concatenates back to exactly the input bytes -- the holdover never loses, splits,
or duplicates a byte no matter where the token boundaries fall (R5.2, R5.5).

Property 2 (Plain_Mode byte parity): Plain_Mode output equals the concatenated
input bytes with nothing added or dropped and contains no `0x1B` byte. This is
the harness-level byte-conservation guard; the tokenizer-backed R17.2 check at
the Plain_Mode checkpoint (m8-byte-parity.sh) is the authoritative guard against
the "sawit"-for-"saw it" defect (R7.1, R7.2).

Property 3 (TUI reconstruction round-trip): in TUI_Mode, applying the three break
dispositions to the rendered stream -- turn each Streamer-inserted word-boundary
break back into one space, delete each mid-word break, keep model newlines --
yields the input *up to whitespace normalization* (R7.3, R7.4, R7.5, 5.4).

  WHITESPACE NORMALIZATION (R7.4): in TUI_Mode the only difference between the
  reconstruction and the input is a single trailing-whitespace normalization at a
  line end, per the atomic pending-run rule (design.md). A run of inter-word
  spaces is preserved byte for byte when it fits within one rendered line; a run
  the Streamer replaced with a word-boundary break reconstructs to exactly one
  space; a run at a line start (column zero) that did not fit reduces to zero; and
  a run immediately before a model newline or at the end of the answer is dropped.
  `whitespace_normalize` encodes exactly this rule, independently of the renderer.
  Property 2 (Plain_Mode) remains the authoritative byte-for-byte guard.

Property 4 (wrap width never exceeded): in TUI_Mode, no rendered line exceeds
Wrap_Width display columns, including for words longer than Wrap_Width that begin
at a non-zero column (R6.1, R6.4, 4.4).

Property 5 (words split only when longer than the line): a word whose length is
at most Wrap_Width is rendered unbroken on one line; a word longer than
Wrap_Width is broken only at Wrap_Width-column boundaries (R6.2, R6.3, R6.5).

The Python `tui_stream` below is an independent reference model of the Streamer's
TUI rendering; a disagreement between it and the COBOL Streamer is a real finding
to investigate (steering: the reference is right until proven otherwise), never a
reference to quietly bend to match.
"""

from __future__ import annotations

import struct
import subprocess
from pathlib import Path

from harness import PBT, Run, driver_name
from hypothesis import example, given
from hypothesis import strategies as st

REPO_ROOT = Path(__file__).resolve().parents[2]
HARNESS = REPO_ROOT / "build" / "streamer-harness"

ESC = b"\x1b"
NL = 0x0A
SPACE = 0x20

# The fixed record read by tests/cobol/streamer-harness.cob: mode (1 byte),
# wrap and nslices (int32 LE each), then 256 int32 slice lengths and a 4096-byte
# data field. Both sides must agree on these caps exactly.
MAX_SLICES = 256
MAX_DATA = 4096
HEADER = struct.Struct("<cii")

# Word characters used by the TUI generators: a mix of 1/2/3/4-byte UTF-8 code
# points, none of which is a space (0x20) or newline (0x0A), so the Streamer
# classifies each as a word character worth exactly one display column.
WORD_CODEPOINTS = [ord("a"), ord("b"), ord("x"), ord("Z"), ord("7"), 0x00E9, 0x2014, 0x1F600]


def ensure_harness() -> None:
    """Build/refresh build/streamer-harness through make. make's rule has real
    dependencies on the Streamer sources, so this relinks only when streamer.cob
    (or a copybook it uses) changed and is a no-op otherwise; always invoking it
    keeps `make t` testing the current Streamer rather than a stale binary."""
    subprocess.run(["make", "build/streamer-harness"], cwd=REPO_ROOT, check=True)


def run_streamer(mode: bytes, wrap: int, slices: list[bytes]) -> bytes:
    """Drive the harness with one case; return the raw rendered output bytes."""
    data = b"".join(slices)
    assert len(data) <= MAX_DATA, f"data {len(data)} > {MAX_DATA}"
    assert len(slices) <= MAX_SLICES, f"{len(slices)} slices > {MAX_SLICES}"
    lens = [len(s) for s in slices]
    record = HEADER.pack(mode, wrap, len(slices))
    record += b"".join(struct.pack("<i", n) for n in lens)
    record += b"\x00" * 4 * (MAX_SLICES - len(slices))
    record += data.ljust(MAX_DATA, b"\x00")
    assert len(record) == 1 + 4 + 4 + MAX_SLICES * 4 + MAX_DATA
    proc = subprocess.run([str(HARNESS)], input=record, capture_output=True, timeout=30)
    if proc.returncode != 0:
        raise RuntimeError(
            f"streamer-harness exited {proc.returncode}: "
            f"{proc.stdout!r} {proc.stderr.decode(errors='replace')}"
        )
    return proc.stdout


# --- the reference TUI renderer and the whitespace normalizer -----------------
#
# tui_stream is an independent model of cobol/streamer.cob's TUI classify + wrap
# path under the atomic pending-run rule (design.md, M8): a maximal run of spaces
# between content is held as a *pending separator run* of length k (none of its
# bytes written yet) and resolved only when the next word commits, a model
# newline arrives, or the stream ends. It returns (rendered, recon): `rendered`
# is the byte stream the Streamer writes, and `recon` is that stream with the
# three break dispositions already applied (word-boundary break -> one space,
# mid-word break -> deleted, model newline -> kept, literal spaces -> themselves).
# recon is therefore exactly "reconstruct(rendered)"; Property 3 then checks
# recon == whitespace_normalize(input, wrap), where whitespace_normalize computes
# the expected reconstruction directly from the input and width by the same rule
# through a separate code path, so the equality is a real R7.4 check and not a
# tautology.


def tui_stream(chars: list[int], wrap: int) -> tuple[bytes, bytes]:
    """Reference model of the TUI Streamer. `chars` is the input code points."""
    rendered: list[int] = []
    recon: list[int] = []
    col = 0
    word: list[int] = []  # the pending word's code points
    pending = 0  # length of the pending separator run before the next word

    def emit_char(cp: int) -> None:
        rendered.append(cp)
        recon.append(cp)

    def write_word() -> None:
        # Write the pending word at the current column; chunk it (R6.5) only when
        # it is longer than the line, in which case the caller has already put us
        # at column 0. Leaves `col` at the column after the word.
        nonlocal col, word
        word_cols = len(word)
        if word_cols > wrap:
            pos = 0
            rem = word_cols
            while rem > wrap:
                for cp in word[pos : pos + wrap]:
                    emit_char(cp)
                rendered.append(NL)  # mid-word break: recon deletes it
                pos += wrap
                rem -= wrap
            for cp in word[pos:]:
                emit_char(cp)
            col = rem
        else:
            for cp in word:
                emit_char(cp)
            col += word_cols
        word = []

    def write_spaces(k: int) -> None:
        nonlocal col
        for _ in range(k):
            rendered.append(SPACE)
            recon.append(SPACE)
        col += k

    def commit_word() -> None:
        # Resolve the pending run of `pending` spaces together with the word.
        nonlocal col, word, pending
        if not word:
            return
        k = pending
        pending = 0
        word_cols = len(word)
        if col == 0:
            if k + word_cols <= wrap:
                write_spaces(k)  # leading run fits: preserved byte for byte
                write_word()
            else:
                write_word()  # does not fit at col 0: run dropped, no break
        else:
            if col + k + word_cols <= wrap:
                write_spaces(k)
                write_word()
            else:
                rendered.append(NL)  # word-boundary break replaces the whole run
                recon.append(SPACE)  # -> exactly one space
                col = 0
                write_word()

    for cp in chars:
        if cp == NL:
            if word:
                commit_word()
            pending = 0  # a run before a model newline is trailing: dropped
            rendered.append(NL)  # model newline: kept in both
            recon.append(NL)
            col = 0
        elif cp == SPACE:
            if word:
                commit_word()
            pending += 1
        else:
            word.append(cp)
    commit_word()  # ST-END commits the pending word; a trailing run is dropped

    def to_bytes(cps: list[int]) -> bytes:
        return "".join(chr(c) for c in cps).encode("utf-8")

    return to_bytes(rendered), to_bytes(recon)


def whitespace_normalize(chars: list[int], wrap: int) -> bytes:
    """The input the TUI round-trip recovers, computed directly from the input
    and the Wrap_Width by the atomic pending-run rule (design.md, M8) through a
    code path independent of tui_stream: it tracks the rendered column and the
    pending separator run exactly as the Streamer does, but emits the
    reconstruction (words with their resolved separators, model newlines kept,
    mid-word and word-boundary breaks already reconstructed) rather than the
    rendered byte stream. A pending run resolves to the k literal spaces when the
    whole group fits on the line, to exactly one space when it does not fit and
    the column is non-zero (a word-boundary break stood there), to zero when it
    does not fit at a line start, and to zero when it is trailing before a model
    newline or at the end of the answer."""
    out: list[int] = []
    col = 0
    word: list[int] = []
    pending = 0

    def col_after_word(start_col: int, word_cols: int) -> int:
        # The column the renderer leaves after writing a word that starts at
        # start_col: the chunk remainder when the word is over-long (it was moved
        # to column 0 first), else start_col + word_cols.
        if word_cols > wrap:
            rem = word_cols
            while rem > wrap:
                rem -= wrap
            return rem
        return start_col + word_cols

    def commit_word() -> None:
        nonlocal col, word, pending
        if not word:
            return
        k = pending
        pending = 0
        word_cols = len(word)
        if col == 0:
            if k + word_cols <= wrap:
                out.extend([SPACE] * k)  # leading run fits: preserved
                col = col_after_word(k, word_cols)
            else:
                col = col_after_word(0, word_cols)  # run dropped at col 0
        else:
            if col + k + word_cols <= wrap:
                out.extend([SPACE] * k)
                col = col_after_word(col + k, word_cols)
            else:
                out.append(SPACE)  # word-boundary break -> one space
                col = col_after_word(0, word_cols)
        out.extend(word)
        word = []

    for cp in chars:
        if cp == NL:
            if word:
                commit_word()
            pending = 0  # trailing run before a model newline: dropped
            out.append(NL)
            col = 0
        elif cp == SPACE:
            if word:
                commit_word()
            pending += 1
        else:
            word.append(cp)
    commit_word()  # a trailing run at the end of the stream is dropped
    return "".join(chr(c) for c in out).encode("utf-8")


def line_columns(rendered: bytes) -> list[int]:
    """Display columns per rendered line (one column per code point; 0x0A ends a
    line). Decoding the whole stream and counting characters between newlines."""
    text = rendered.decode("utf-8")
    return [len(line) for line in text.split("\n")]


# --- generators ---------------------------------------------------------------

# Property 1/2: valid UTF-8 text (no NUL, no surrogates) split into tokens at
# arbitrary byte boundaries, including mid-character, to exercise the holdover.
# U+001B (ESC) is excluded so Property 2's "the Streamer introduces no escape
# byte" is a meaningful check on the output (the model answer the Streamer
# carries never contains an escape; the router is the only escape-byte holder).
plain_text = st.text(
    alphabet=st.characters(min_codepoint=1, max_codepoint=0x2FFFF, blacklist_categories=("Cs",)),
    max_size=40,
).map(lambda s: s.replace("\x1b", ""))


@st.composite
def byte_splittings(draw: st.DrawFn) -> tuple[bytes, list[bytes]]:
    """A valid-UTF-8 byte string and one arbitrary splitting of it into slices."""
    data = draw(plain_text).encode("utf-8")
    n = len(data)
    if n <= 1:
        slices = [data] if data else []
        return data, slices
    cut_count = draw(st.integers(min_value=0, max_value=min(10, n - 1)))
    cuts = sorted(draw(st.sets(st.integers(min_value=1, max_value=n - 1), max_size=cut_count)))
    slices = []
    prev = 0
    for c in cuts:
        slices.append(data[prev:c])
        prev = c
    slices.append(data[prev:])
    slices = [s for s in slices if s]
    return data, slices


# Property 3: a TUI character stream assembled from words, space runs (1..3), and
# model newlines. The word code points are the multi-byte mix above. The explicit
# @example cases below guarantee the task's required features (multiple
# consecutive spaces, a leading space, a trailing space, a model 0x0A).
word_cp = st.sampled_from(WORD_CODEPOINTS)
word_run = st.lists(word_cp, min_size=1, max_size=14)
space_run = st.lists(st.just(SPACE), min_size=1, max_size=3)
newline_run = st.just([NL])
tui_piece = st.one_of(word_run, space_run, newline_run)
tui_chars = st.lists(tui_piece, max_size=10).map(lambda pieces: [cp for p in pieces for cp in p])
wrap_width = st.integers(min_value=1, max_value=20)

# A TUI character stream that MUST contain at least one word longer than
# Wrap_Width beginning at a non-zero column (Property 4's required shape): a lead
# word, a single space, then a long word, plus arbitrary trailing pieces.
long_word = st.integers(min_value=1, max_value=40).map(lambda k: [ord("x")] * k)


@st.composite
def overlong_at_nonzero_col(draw: st.DrawFn) -> tuple[list[int], int]:
    """A stream whose over-long word starts at a non-zero column, with a
    Wrap_Width strictly smaller than that word (so it must be chunked)."""
    wrap = draw(st.integers(min_value=1, max_value=10))
    lead = draw(st.lists(word_cp, min_size=1, max_size=wrap))
    big = draw(st.integers(min_value=wrap + 1, max_value=wrap + 25))
    chars = lead + [SPACE] + [ord("x")] * big
    tail = draw(st.lists(tui_piece, max_size=4).map(lambda ps: [cp for p in ps for cp in p]))
    return chars + tail, wrap


# Property 5: a single word (so it begins at column 0), length and wrap chosen so
# both the fits-unbroken and the must-break regimes are exercised.
@st.composite
def single_word_case(draw: st.DrawFn) -> tuple[list[int], int]:
    wrap = draw(st.integers(min_value=1, max_value=12))
    length = draw(st.integers(min_value=1, max_value=40))
    word = draw(st.lists(word_cp, min_size=length, max_size=length))
    return word, wrap


def random_slicing(draw: st.DrawFn, data: bytes) -> list[bytes]:
    """Split `data` into tokens at arbitrary byte boundaries (mid-character
    allowed), so TUI cases exercise the holdover as well as the wrap."""
    n = len(data)
    if n <= 1:
        return [data] if data else []
    cut_count = draw(st.integers(min_value=0, max_value=min(6, n - 1)))
    cuts = sorted(draw(st.sets(st.integers(min_value=1, max_value=n - 1), max_size=cut_count)))
    slices = []
    prev = 0
    for c in cuts:
        slices.append(data[prev:c])
        prev = c
    slices.append(data[prev:])
    return [s for s in slices if s]


# --- Property 1 ---------------------------------------------------------------


def property_1_holdover(run: Run) -> bool:
    """Holdover never loses or splits a byte for any token splitting."""
    title = "Property 1: UTF-8 holdover concatenates back to the input for any splitting"

    # Feature: m8-streaming-tui, Property 1: UTF-8 holdover never splits a character
    # **Validates: Requirements 5.2, 5.5**
    @PBT
    @given(byte_splittings())
    def prop(case: tuple[bytes, list[bytes]]) -> None:
        data, slices = case
        out = run_streamer(b"P", 0, slices)
        assert out == data, (
            f"Plain_Mode holdover lost/split bytes: slices={[s.hex() for s in slices]} "
            f"out={out!r} data={data!r}"
        )

    return run.property(prop, title)


# --- Property 2 ---------------------------------------------------------------


def property_2_plain_parity(run: Run) -> bool:
    """Plain_Mode output equals the input bytes exactly, with no escape byte."""
    title = "Property 2: Plain_Mode output equals the input bytes and holds no escape byte"

    # Feature: m8-streaming-tui, Property 2: Plain_Mode byte parity
    # **Validates: Requirements 7.1, 7.2**
    @PBT
    @given(byte_splittings())
    def prop(case: tuple[bytes, list[bytes]]) -> None:
        data, slices = case
        out = run_streamer(b"P", 0, slices)
        assert out == data, f"Plain_Mode output != input: out={out!r} data={data!r}"
        assert ESC not in out, f"Plain_Mode output holds an escape byte: out={out!r}"

    return run.property(prop, title)


# --- Property 3 ---------------------------------------------------------------


def property_3_reconstruction(run: Run) -> bool:
    """TUI reconstruction round-trips to the input up to whitespace normalization."""
    title = "Property 3: TUI reconstruction round-trips to the input (up to space collapse)"

    # Feature: m8-streaming-tui, Property 3: TUI reconstruction round-trip
    # **Validates: Requirements 7.3, 7.4, 7.5, 5.4**
    @PBT
    @given(st.data(), tui_chars, wrap_width)
    @example(data=None, chars=[ord("a"), SPACE, SPACE, SPACE, ord("b")], wrap=10)  # 3 spaces
    @example(data=None, chars=[SPACE, ord("a"), ord("b")], wrap=10)  # leading space
    @example(data=None, chars=[ord("a"), ord("b"), SPACE], wrap=10)  # trailing space
    @example(data=None, chars=[ord("a"), NL, ord("b")], wrap=10)  # model newline
    @example(data=None, chars=[ord("a"), SPACE, SPACE, NL, SPACE, ord("b")], wrap=5)  # mix
    def prop(data: st.DataObject | None, chars: list[int], wrap: int) -> None:
        raw = "".join(chr(c) for c in chars).encode("utf-8")
        slices = random_slicing(data.draw, raw) if data is not None else [raw] if raw else []
        out = run_streamer(b"T", wrap, slices)
        rendered, recon = tui_stream(chars, wrap)
        assert out == rendered, (
            f"TUI render disagrees with the reference: wrap={wrap} chars={chars} "
            f"out={out!r} rendered={rendered!r}"
        )
        expected = whitespace_normalize(chars, wrap)
        assert recon == expected, (
            f"TUI reconstruction != normalized input: wrap={wrap} chars={chars} "
            f"recon={recon!r} expected={expected!r}"
        )

    return run.property(prop, title)


# --- Property 4 ---------------------------------------------------------------


def property_4_wrap_width(run: Run) -> bool:
    """No rendered line exceeds Wrap_Width, even for over-long words mid-line."""
    title = "Property 4: no rendered line exceeds Wrap_Width (incl. over-long words mid-line)"

    # Feature: m8-streaming-tui, Property 4: Wrap width is never exceeded
    # **Validates: Requirements 6.1, 6.4, 4.4**
    @PBT
    @given(overlong_at_nonzero_col())
    def prop(case: tuple[list[int], int]) -> None:
        chars, wrap = case
        out = run_streamer(b"T", wrap, [("".join(chr(c) for c in chars)).encode("utf-8")])
        for width in line_columns(out):
            assert width <= wrap, (
                f"a rendered line is {width} columns > Wrap_Width {wrap}: chars={chars} out={out!r}"
            )

    return run.property(prop, title)


# --- Property 5 ---------------------------------------------------------------


def property_5_word_splitting(run: Run) -> bool:
    """A word <= Wrap_Width is unbroken; a longer word breaks only at Wrap_Width."""
    title = "Property 5: short words stay whole, long words break only at Wrap_Width"

    # Feature: m8-streaming-tui, Property 5: words are not split unless longer than the line
    # **Validates: Requirements 6.2, 6.3, 6.5**
    @PBT
    @given(single_word_case())
    def prop(case: tuple[list[int], int]) -> None:
        word, wrap = case
        word_bytes = "".join(chr(c) for c in word).encode("utf-8")
        out = run_streamer(b"T", wrap, [word_bytes])
        text = out.decode("utf-8")
        lines = text.split("\n")
        if len(word) <= wrap:
            assert "\n" not in text, (
                f"a word of {len(word)} cols <= Wrap_Width {wrap} was split: out={out!r}"
            )
            assert out == word_bytes, f"short word altered: out={out!r} word={word_bytes!r}"
        else:
            # every line but the last is exactly Wrap_Width columns; the last is
            # 1..Wrap_Width; the break is only ever at a Wrap_Width boundary.
            for ln in lines[:-1]:
                assert len(ln) == wrap, (
                    f"a long word broke at {len(ln)} cols, not at Wrap_Width {wrap}: out={out!r}"
                )
            assert 1 <= len(lines[-1]) <= wrap, f"final chunk width out of range: out={out!r}"
            assert "".join(lines) == "".join(chr(c) for c in word), (
                f"long word chunks do not reassemble to the word: out={out!r}"
            )

    return run.property(prop, title)


def main() -> None:
    ensure_harness()
    run = Run()
    property_1_holdover(run)
    property_2_plain_parity(run)
    property_3_reconstruction(run)
    property_4_wrap_width(run)
    property_5_word_splitting(run)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
