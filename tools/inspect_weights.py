"""Weight_Inspector: print the Weight_Header and Tensor_Directory of a Weight_File.

Runs `open_weights(path, verify_payload=False)`: checks 1 to 14 run, the
Payload_Checksum is not recomputed. Prints one `name value` line per header
field in field order, then one line per tensor:
`<i> <name> [<d0>, <d1>] offset=<n> bytes=<n>`.
On any failure prints `INSPECT: error: <path>: <check or reason>` and exits 1.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

from tools.binfmt import TYPES
from tools.convert_weights import DEFAULT_OUT_DIR, OUT_NAME
from tools.weight_format import HEADER_FIELDS, WeightFormatError, open_weights

DEFAULT_PATH = DEFAULT_OUT_DIR / OUT_NAME
DIGEST_FIELDS = ("source_sha256", "payload_sha256")


def format_value(name: str, type_name: str, value) -> str:
    """Text for one header field value, following the inspector rules."""
    if name == "magic":
        return value.decode("ascii", errors="backslashreplace")
    if name in DIGEST_FIELDS:
        return value.hex()
    if name.startswith("reserved"):
        return "zero" if not any(value) else "NONZERO"
    if type_name == "f64":
        return repr(float(value))
    if type_name in TYPES:
        return str(int(value))
    return value.hex()


def header_lines(header: dict) -> list[str]:
    return [f"{f.name} {format_value(f.name, f.type, header[f.name])}" for f in HEADER_FIELDS]


def tensor_lines(entries) -> list[str]:
    return [
        f"{i} {e.name} [{', '.join(str(d) for d in e.dims[: e.ndim])}] "
        f"offset={e.data_offset} bytes={e.byte_length}"
        for i, e in enumerate(entries)
    ]


def inspect(path: Path) -> list[str]:
    with open_weights(path, verify_payload=False) as wf:
        return header_lines(wf.header) + tensor_lines(wf.entries)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="tools.inspect_weights", description=__doc__.split("\n")[0]
    )
    parser.add_argument("path", nargs="?", type=Path, default=DEFAULT_PATH)
    args = parser.parse_args(argv)
    try:
        lines = inspect(args.path)
    except WeightFormatError as exc:
        print(f"INSPECT: error: {args.path}: {exc.check} ({exc.detail})")
        return 1
    except OSError as exc:
        print(f"INSPECT: error: {args.path}: {exc.strerror or exc}")
        return 1
    except Exception as exc:  # one line, never a traceback
        print(f"INSPECT: error: {args.path}: {type(exc).__name__}: {exc}")
        return 1
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
