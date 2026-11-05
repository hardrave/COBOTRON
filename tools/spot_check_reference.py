"""Build the spot-check reference `.npy` from the COBOL manifest (task 4.7).

The `build/test-weight-loader` driver's spot-check reads a few hundred float32
values through the Weight_Loader's pointers and writes two files: a
Raw_Float32_Dump (the values in read order) and a manifest of the positions it
read, one `<tensor_name> <flat_index>` line per value, in the same order. This
helper reads that manifest, reads the identical positions with the
authoritative Weight_Reader (`tools.weight_format.open_weights`), and writes the
reference values as a float32 `.npy`. The Comparison_Tool
(`tools.compare_dump`) then checks the dump against this reference byte-for-byte
with zero tolerance (R9.2, R9.3).

Reading the manifest the COBOL side emitted — rather than hardcoding positions
here — keeps the dump and the reference reading exactly the same positions in
the same order, so the two can never silently diverge.

The payload checksum is skipped (`verify_payload=False`): the 14 structural
checks still run, and hashing the 4.9 GB payload on every spot-check run is
needless (the committed payload is covered by the Weight_Reader suite).
"""

from __future__ import annotations

import sys
from pathlib import Path

import numpy as np

from tools.weight_format import open_weights


def main(argv: list[str] | None = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    if len(argv) != 3:
        print("usage: tools.spot_check_reference WEIGHTS MANIFEST OUT", flush=True)
        return 1
    weights_path, manifest_path, out_path = argv

    positions: list[tuple[str, int]] = []
    for line in Path(manifest_path).read_text().splitlines():
        line = line.strip()
        if not line:
            continue
        name, index = line.rsplit(None, 1)
        positions.append((name, int(index)))

    if not positions:
        print(f"SPOT-CHECK-REF: manifest {manifest_path} is empty", flush=True)
        return 1

    values = np.empty(len(positions), dtype="<f4")
    flat_cache: dict[str, np.ndarray] = {}
    with open_weights(weights_path, verify_payload=False) as wf:
        for i, (name, index) in enumerate(positions):
            if name not in flat_cache:
                flat_cache[name] = wf.tensor(name).reshape(-1)
            flat = flat_cache[name]
            if not 0 <= index < flat.size:
                print(
                    f"SPOT-CHECK-REF: index {index} out of range for {name} (size {flat.size})",
                    flush=True,
                )
                return 1
            values[i] = flat[index]
        # Drop every mmap-backed view before the context closes the mapping;
        # an exported view (including the loop's last `flat`) would make
        # mmap.close() raise BufferError.
        flat = None
        flat_cache.clear()

    np.save(out_path, values)
    print(f"SPOT-CHECK-REF: wrote {values.size} values to {out_path}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
