"""Tests for the COBOL_EXTRA_CHECKS of the Tokenizer_Reader (Requirement 3).

`verify_cobol_checks` runs the two checks the COBOL reader (M4) adds on top of
the seven READER_CHECKS, on an already-parsed, already-valid TokenizerData:

- the committed Tokenizer_File passes both checks (nothing raised);
- a TokenizerData whose Sorted_Index has one adjacent pair swapped is rejected
  with `sorted_index_order` naming the `sorted_index` section;
- a TokenizerData with a class range whose `start` exceeds its `end` is rejected
  with `class_tables` naming that section.

The committed file is only read; the defective inputs are built in memory with
`dataclasses.replace`, never written to disk.
"""

from __future__ import annotations

from dataclasses import replace

from harness import Run, driver_name

from tools import tokenizer_format as tf
from tools.convert_tokenizer import DEFAULT_OUT

TOKENIZER = DEFAULT_OUT


def _expect_raises(run: Run, label: str, data, check: str, section: str) -> None:
    """verify_cobol_checks(data) must raise TokenizerFormatError naming check/section."""
    try:
        tf.verify_cobol_checks(data)
    except tf.TokenizerFormatError as e:
        run.check(
            (e.check, e.section) == (check, section),
            f"{label}: expected {check} ({section}), actual {e.check} ({e.section}): {e}",
        )
        return
    except Exception as e:  # any other error is a bug, not a rejection
        run.check(False, f"{label}: expected {check} ({section}), actual {type(e).__name__}: {e}")
        return
    run.check(False, f"{label}: expected {check} ({section}), actual accepted")


def main() -> None:
    run = Run()
    if not run.check(TOKENIZER.is_file(), f"Tokenizer_File {TOKENIZER} is missing"):
        run.finish(driver_name(__file__))

    try:
        data = tf.open_tokenizer(TOKENIZER)
    except (OSError, tf.TokenizerFormatError) as exc:
        run.check(False, f"open {TOKENIZER}: {exc}")
        run.finish(driver_name(__file__))

    # The committed, valid file passes both extra checks.
    before = run.failures
    try:
        tf.verify_cobol_checks(data)
        print("ok verify_cobol_checks accepts the committed Tokenizer_File", flush=True)
    except tf.TokenizerFormatError as exc:
        run.check(False, f"committed file rejected: {exc}")

    # Swapping one adjacent Sorted_Index pair breaks the strictly-increasing order.
    index = list(data.sorted_index)
    index[0], index[1] = index[1], index[0]
    swapped = replace(data, sorted_index=tuple(index))
    _expect_raises(run, "swapped adjacent pair", swapped, "sorted_index_order", "sorted_index")

    # A class range with start greater than end fails class_tables.
    bad_classes = {**data.classes, "class_letter": ((50, 10),)}
    bad_range = replace(data, classes=bad_classes)
    _expect_raises(run, "start exceeds end", bad_range, "class_tables", "class_letter")

    if run.failures == before:
        print("ok COBOL_EXTRA_CHECKS pass the valid file and name each defect", flush=True)
    run.finish(driver_name(__file__))


if __name__ == "__main__":
    main()
