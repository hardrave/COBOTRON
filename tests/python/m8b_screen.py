"""A scroll-region-aware terminal screen model for the M8b full-screen pty checks.

The M8a pty helpers only need to STRIP escape sequences out of a capture and
look at the remaining text (banner, answer, status line). M8b's pinned-header
and scroll-containment checks need more than that: they must know *which row and
column* each printed byte landed on, which rows the Pinned_Header occupies, and
whether the conversation stays inside the Scroll_Region. That needs a model that
actually interprets the cursor and scroll-region escapes, not just deletes them.

This is a deliberately small, purpose-built VT100-ish model (option (a) in M8b
task 5.1) rather than a `pyte` dependency: it tracks exactly the sequences the
Output_Router emits and nothing more, so the project's pinned `requirements.lock`
stays untouched. It interprets:

  * CUP   ESC[{row};{col}H  (and ESC[H)  -- absolute cursor move (1-based)
  * DECSTBM ESC[{top};{bottom}r / ESC[r  -- set / reset the scroll region
  * ED    ESC[2J / ESC[J / ESC[1J        -- erase (whole / to-end / to-start)
  * EL    ESC[2K / ESC[K / ESC[1K        -- erase line
  * alt   ESC[?1049h / ESC[?1049l        -- enter / leave the alternate screen
  * DECSC ESC7 / DECRC ESC8              -- save / restore the cursor
  * CR / LF / BS                         -- carriage return, linefeed w/ scroll
  * SGR ESC[...m, cursor shape ESC[.. q  -- consumed, no effect on the grid

`strip_escapes` extends the M8a CSI-stripping regex to also remove the two-byte
ESC7 / ESC8 forms (the M8a regex only matched ESC[... CSI sequences, so it left
DECSC / DECRC bytes behind) and the M8c OSC sequences (ESC ] ... terminated by
BEL 0x07 or ST ESC-backslash), so the cursor-colour bytes OR-CURSOR-COLOR emits
(OSC-12 set / OSC-112 reset) do not pollute the content assertions. The content
assertions reuse it.
"""

from __future__ import annotations

import re

# ESC byte.
ESC = 0x1B

# A CSI sequence: ESC [ <params 0x30-0x3f> <intermediates 0x20-0x2f>
# <final 0x40-0x7e>. This matches every CSI the Output_Router emits, M8a and
# M8b alike: ESC[1;32m, ESC[0m, ESC[2 q, ESC[0 q, ESC[2J, ESC[H, and the M8b
# full-screen forms ESC[?1049h, ESC[?1049l, ESC[{n};{m}r, ESC[r, ESC[{n};{m}H.
# The second alternative, ESC7 / ESC8, is the two-byte DECSC / DECRC pair that
# has no '[' and so is NOT matched by the CSI alternative -- the extension M8b
# task 5.1 calls for.
#
# The third alternative is an OSC sequence (M8c task 6.1): ESC ] <content>
# terminated by BEL (0x07) or ST (ESC backslash). Unlike a CSI (ESC [) this has
# no fixed final-byte range, it runs to an explicit terminator, so OR-CURSOR-COLOR's
# OSC-12 (ESC]12;#00ff00 BEL) and OSC-112 (ESC]112 BEL) must be matched as a
# whole. The content run excludes BEL and ESC so an unterminated OSC does not
# swallow the rest of the stream.
_STRIP = re.compile(
    rb"\x1b\[[\x30-\x3f]*[\x20-\x2f]*[\x40-\x7e]"
    rb"|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"
    rb"|\x1b[78]"
)


def strip_escapes(data: bytes) -> bytes:
    """Remove every CSI sequence, each OSC sequence, and the two-byte ESC7/ESC8."""
    return _STRIP.sub(b"", data)


class Screen:
    """A fixed-size character grid updated by feeding it a terminal byte stream.

    Rows and columns are 1-based in the public surface (matching the terminal
    escapes); the backing grid is a list of `rows` lists of `cols` single-char
    strings, space-filled. Printable bytes are decoded as UTF-8 (one grid cell
    per decoded code point) so a multi-byte character does not over-count
    columns.
    """

    def __init__(self, rows: int = 24, cols: int = 80) -> None:
        if rows < 1 or cols < 1:
            raise ValueError("screen must be at least 1x1")
        self.rows = rows
        self.cols = cols
        self.grid: list[list[str]] = [[" "] * cols for _ in range(rows)]
        self.cur_row = 1
        self.cur_col = 1
        self.scroll_top = 1
        self.scroll_bottom = rows
        self._saved = (1, 1)
        self.alt_screen = False
        # Pending UTF-8 continuation bytes carried across a feed() boundary.
        self._utf8_hold = bytearray()

    # -- grid access -----------------------------------------------------------

    def row_text(self, row: int, rstrip: bool = False) -> str:
        """The 1-based row as a string; optionally with trailing spaces removed."""
        text = "".join(self.grid[row - 1])
        return text.rstrip() if rstrip else text

    def rows_text(self, rstrip: bool = False) -> list[str]:
        """All rows top to bottom as strings."""
        return [self.row_text(r, rstrip=rstrip) for r in range(1, self.rows + 1)]

    @property
    def cursor(self) -> tuple[int, int]:
        """The current cursor position as (row, col), 1-based."""
        return (self.cur_row, self.cur_col)

    @property
    def scroll_region(self) -> tuple[int, int]:
        """The current scroll region as (top, bottom), 1-based inclusive."""
        return (self.scroll_top, self.scroll_bottom)

    def left_pad(self, row: int) -> int:
        """Number of leading blank columns on a row (its left padding)."""
        text = self.row_text(row)
        return len(text) - len(text.lstrip(" "))

    # -- feeding ---------------------------------------------------------------

    def feed(self, data: bytes) -> Screen:
        """Interpret `data` and update the grid; returns self for chaining."""
        buf = bytes(self._utf8_hold) + bytes(data)
        self._utf8_hold = bytearray()
        i = 0
        n = len(buf)
        while i < n:
            b = buf[i]
            if b == ESC:
                nxt = self._handle_escape(buf, i)
                if nxt is None:
                    # Incomplete escape at the end of the chunk: carry it over.
                    self._utf8_hold = bytearray(buf[i:])
                    return self
                i = nxt
            elif b == 0x0D:  # CR
                self.cur_col = 1
                i += 1
            elif b == 0x0A:  # LF
                self._linefeed()
                i += 1
            elif b == 0x08:  # BS
                if self.cur_col > 1:
                    self.cur_col -= 1
                i += 1
            elif b < 0x20 or b == 0x7F:
                # Other C0 control bytes (TAB, BEL, ...) do not change the grid
                # in a way these checks care about; skip them.
                i += 1
            else:
                # Printable run: gather consecutive non-control, non-ESC bytes
                # and decode as UTF-8 so one code point == one cell.
                j = i
                while j < n and buf[j] >= 0x20 and buf[j] != ESC and buf[j] != 0x7F:
                    j += 1
                run = buf[i:j]
                self._put_text(run)
                i = j
        return self

    def _put_text(self, run: bytes) -> None:
        text, hold = _decode_utf8_prefix(run)
        self._utf8_hold += hold
        for ch in text:
            self._put_char(ch)

    def _put_char(self, ch: str) -> None:
        if self.cur_col > self.cols:
            # Auto-wrap at the right margin before placing the next character.
            self.cur_col = 1
            self._linefeed()
        self.grid[self.cur_row - 1][self.cur_col - 1] = ch
        self.cur_col += 1

    def _linefeed(self) -> None:
        if self.cur_row == self.scroll_bottom:
            self._scroll_up()
        elif self.cur_row < self.rows:
            self.cur_row += 1

    def _scroll_up(self) -> None:
        top = self.scroll_top - 1
        bot = self.scroll_bottom - 1
        blank = [" "] * self.cols
        # Lines above `top` and below `bot` stay byte-identical; only the region
        # shifts up by one, with a fresh blank row at the bottom margin.
        self.grid[top : bot + 1] = self.grid[top + 1 : bot + 1] + [blank]

    # -- escape handling -------------------------------------------------------

    def _handle_escape(self, buf: bytes, i: int) -> int | None:
        """Consume one escape sequence starting at buf[i] (== ESC). Return the
        index just past it, or None if the sequence is truncated at end-of-chunk."""
        n = len(buf)
        if i + 1 >= n:
            return None
        second = buf[i + 1]
        if second == 0x5B:  # '[' -> CSI
            j = i + 2
            params = bytearray()
            while j < n and not (0x40 <= buf[j] <= 0x7E):
                params.append(buf[j])
                j += 1
            if j >= n:
                return None  # truncated CSI
            self._csi(bytes(params), buf[j])
            return j + 1
        if second == 0x5D:  # ']' -> OSC: consume to the terminator, no grid effect.
            # An OSC sets a terminal property (here the cursor colour); it moves
            # no cursor and writes no cell. Run to BEL (0x07) or ST (ESC '\').
            j = i + 2
            while j < n:
                if buf[j] == 0x07:  # BEL terminator
                    return j + 1
                if buf[j] == ESC:
                    if j + 1 >= n:
                        return None  # truncated ST at end-of-chunk
                    if buf[j + 1] == 0x5C:  # ST == ESC backslash
                        return j + 2
                    # An ESC that is not an ST ends the OSC abnormally; stop so
                    # the stray ESC is re-examined as the start of a new escape.
                    return j
                j += 1
            return None  # truncated OSC at end-of-chunk
        if second == 0x37:  # ESC7 -> DECSC save cursor
            self._saved = (self.cur_row, self.cur_col)
            return i + 2
        if second == 0x38:  # ESC8 -> DECRC restore cursor
            self.cur_row, self.cur_col = self._saved
            return i + 2
        # Any other two-byte escape (ESC=, ESC>, charset selects): consume and
        # ignore. The Output_Router emits none of these, so this is a safety net.
        return i + 2

    def _csi(self, params: bytes, final: int) -> None:
        if params.startswith(b"?"):
            self._private_mode(params, final)
            return
        nums = _parse_params(params)
        if final in (0x48, 0x66):  # 'H' CUP / 'f' HVP
            row = nums[0] if len(nums) >= 1 and nums[0] else 1
            col = nums[1] if len(nums) >= 2 and nums[1] else 1
            self.cur_row = _clamp(row, 1, self.rows)
            self.cur_col = _clamp(col, 1, self.cols)
        elif final == 0x72:  # 'r' DECSTBM
            if not nums or (len(nums) == 1 and not nums[0]):
                self.scroll_top = 1
                self.scroll_bottom = self.rows
            else:
                top = nums[0] if nums[0] else 1
                bottom = nums[1] if len(nums) >= 2 and nums[1] else self.rows
                top = _clamp(top, 1, self.rows)
                bottom = _clamp(bottom, 1, self.rows)
                if top < bottom:
                    self.scroll_top = top
                    self.scroll_bottom = bottom
            # DECSTBM homes the cursor (origin mode off -> absolute 1,1).
            self.cur_row = 1
            self.cur_col = 1
        elif final == 0x4A:  # 'J' ED erase in display
            self._erase_display(nums[0] if nums else 0)
        elif final == 0x4B:  # 'K' EL erase in line
            self._erase_line(nums[0] if nums else 0)
        # 'm' SGR, 'q' cursor shape, and anything else: no grid effect.

    def _private_mode(self, params: bytes, final: int) -> None:
        # params looks like b"?1049" (and final 'h' set / 'l' reset).
        try:
            mode = int(params[1:])
        except ValueError:
            return
        if mode == 1049:
            if final == 0x68:  # 'h' enter alternate screen
                self.alt_screen = True
                self._erase_display(2)
                self.cur_row = 1
                self.cur_col = 1
            elif final == 0x6C:  # 'l' leave alternate screen
                self.alt_screen = False
        # ?25h/l (cursor visibility) and any other private mode: ignored.

    def _erase_display(self, mode: int) -> None:
        blank = " "
        if mode == 2 or mode == 3:
            for r in range(self.rows):
                self.grid[r] = [blank] * self.cols
        elif mode == 0:  # cursor to end of screen
            self._erase_line(0)
            for r in range(self.cur_row, self.rows):
                self.grid[r] = [blank] * self.cols
        elif mode == 1:  # start of screen to cursor
            for r in range(0, self.cur_row - 1):
                self.grid[r] = [blank] * self.cols
            self._erase_line(1)

    def _erase_line(self, mode: int) -> None:
        r = self.cur_row - 1
        if mode == 2:
            self.grid[r] = [" "] * self.cols
        elif mode == 0:  # cursor to end of line
            for c in range(self.cur_col - 1, self.cols):
                self.grid[r][c] = " "
        elif mode == 1:  # start of line to cursor
            for c in range(0, self.cur_col):
                if c < self.cols:
                    self.grid[r][c] = " "


def _parse_params(params: bytes) -> list[int]:
    """Split a CSI parameter string on ';' into ints; empty params become 0."""
    if not params:
        return []
    out: list[int] = []
    for part in params.split(b";"):
        # Strip any trailing intermediate bytes (e.g. the space in "2 ").
        digits = bytes(c for c in part if 0x30 <= c <= 0x39)
        out.append(int(digits) if digits else 0)
    return out


def _clamp(value: int, lo: int, hi: int) -> int:
    return max(lo, min(hi, value))


def _decode_utf8_prefix(run: bytes) -> tuple[str, bytes]:
    """Decode as much of `run` as forms complete UTF-8; return (text, leftover).

    A trailing partial multi-byte sequence is returned as leftover so it can be
    joined with the next chunk rather than becoming a replacement character.
    """
    try:
        return run.decode("utf-8"), b""
    except UnicodeDecodeError as exc:
        # Everything before the bad start is valid; keep the tail only if it is
        # a genuine truncated lead (a complete-but-invalid byte is replaced).
        good = run[: exc.start]
        tail = run[exc.start :]
        if _is_utf8_lead_prefix(tail):
            return good.decode("utf-8"), tail
        return run.decode("utf-8", errors="replace"), b""


def _is_utf8_lead_prefix(tail: bytes) -> bool:
    """True if `tail` is the start of an as-yet-incomplete UTF-8 sequence."""
    if not tail:
        return False
    b0 = tail[0]
    if b0 < 0x80 or (0x80 <= b0 < 0xC0) or b0 >= 0xF8:
        return False  # ASCII, stray continuation, or invalid lead -> not a prefix
    if b0 < 0xE0:
        need = 2
    elif b0 < 0xF0:
        need = 3
    else:
        need = 4
    if len(tail) >= need:
        return False  # enough bytes present; it was genuinely invalid, not partial
    return all(0x80 <= c < 0xC0 for c in tail[1:])
