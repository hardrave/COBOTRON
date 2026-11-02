"""GPT-2 byte-to-unicode table, as used by byte-level BPE.

`tokenizer.json` writes every Regular_Token as a string in which each character
stands for one byte. The 188 printable bytes `!` to `~`, `¡` to `¬` and `®` to
`ÿ` stand for themselves (code point = byte value). The other 68 bytes (controls,
space, DEL, NBSP, soft hyphen and so on) are mapped in increasing byte order to
U+0100, U+0101, ... U+0143. So byte 0x20 (space) is `Ġ` (U+0120) and byte 0x0A
is `Ċ` (U+010A).

The Tokenizer_File stores raw bytes, so the COBOL tokenizer never needs this
table. It is used only offline: by the converter (string to bytes) and by the
tests (bytes back to string).
"""

from __future__ import annotations


def _byte_to_unicode() -> tuple[str, ...]:
    printable = (
        list(range(ord("!"), ord("~") + 1))
        + list(range(ord("¡"), ord("¬") + 1))
        + list(range(ord("®"), ord("ÿ") + 1))
    )
    table = {}
    extra = 0
    for b in range(256):
        if b in printable:
            table[b] = chr(b)
        else:
            table[b] = chr(256 + extra)
            extra += 1
    return tuple(table[b] for b in range(256))


# BYTE_TO_UNICODE[b] is the character that stands for byte b.
BYTE_TO_UNICODE: tuple[str, ...] = _byte_to_unicode()
# The inverse: character -> byte value.
UNICODE_TO_BYTE: dict[str, int] = {c: b for b, c in enumerate(BYTE_TO_UNICODE)}


def encode(data: bytes) -> str:
    """Raw bytes to their byte-level string (one character per byte)."""
    return "".join(BYTE_TO_UNICODE[b] for b in data)


def decode(text: str) -> bytes:
    """Byte-level string back to raw bytes.

    Raises ValueError naming the first character that is not in the table and
    its position, so callers can report it.
    """
    try:
        return bytes(UNICODE_TO_BYTE[c] for c in text)
    except KeyError:
        for i, c in enumerate(text):
            if c not in UNICODE_TO_BYTE:
                raise ValueError(
                    f"character U+{ord(c):04X} at position {i} is not in the GPT-2 byte table"
                ) from None
        raise  # unreachable: some character was missing
