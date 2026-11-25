"""M8c cursor-colour pty check (task 6.4, requirements 10.5, 10.6).

Runs build/cobotron under a pseudo-terminal twice, reusing the shared ModelPty
harness, and asserts the green-cursor OSC sequences behave as M8c wired them:

  * Colour-on run (--theme green): the OSC-12 cursor-colour set
    `ESC]12;#00ff00` is written while running (TU-QUERY-PROMPT, R7.2) and the
    OSC-112 cursor-colour reset `ESC]112` is written on teardown, after the set
    and present in the capture before the process exits (TEARDOWN-FULLSCREEN,
    R7.4). (R10.5)
  * No-colour run (--no-color): the capture contains neither OSC-12 nor OSC-112
    and no ESC (0x1B) byte at all -- the Color_Switch gates every escape. (R10.6)

The two sequences are OSC (Operating System Command) escapes: `ESC ]` followed
by the command and terminated by a BEL byte, not the CSI `ESC [` form. The set
value `#00ff00` matches the green theme's SGR-32 foreground.

Prove-it-bites: the colour-on set/reset assertions are first run on a capture
that mimics a build with the task-4.3 wiring reverted (the full-screen escapes
present, but no OSC-12/OSC-112 cursor-colour bytes) and MUST fail there, so the
check demonstrably catches the missing set/reset.
"""

from __future__ import annotations

import sys

from m8b_pty import ModelPty, report_and_exit

BIN, WEIGHTS, TOKENIZER = sys.argv[1:4]
ROWS, COLS = 24, 80
PROMPT = b"Hi"

# The exact OSC bytes OR-CURSOR-COLOR emits (output-router.cob): set is OSC 12
# with the phosphor green, reset is OSC 112. Matched on their core form (the
# task wording); each is terminated by a BEL (0x07) in the real stream.
CURSOR_SET = b"\x1b]12;#00ff00"
CURSOR_RESET = b"\x1b]112"


def check_cursor_colour_on(cap: bytes) -> list[str]:
    """Colour-on: set written while running, reset written on teardown after it."""
    failures: list[str] = []
    set_idx = cap.find(CURSOR_SET)
    reset_idx = cap.rfind(CURSOR_RESET)

    if set_idx == -1:
        failures.append(
            "no OSC-12 cursor-colour set (ESC]12;#00ff00) found while running"
        )
    if reset_idx == -1:
        failures.append(
            "no OSC-112 cursor-colour reset (ESC]112) found on teardown"
        )
    if set_idx != -1 and reset_idx != -1 and not (set_idx < reset_idx):
        failures.append(
            f"cursor-colour set byte index {set_idx} is not before the reset "
            f"index {reset_idx} (the reset is not the teardown reset)"
        )
    return failures


def check_cursor_colour_off(cap: bytes) -> list[str]:
    """No-colour: no OSC-12, no OSC-112, no ESC byte at all."""
    failures: list[str] = []
    if CURSOR_SET in cap:
        failures.append("OSC-12 cursor-colour set present in a --no-color run")
    if CURSOR_RESET in cap:
        failures.append("OSC-112 cursor-colour reset present in a --no-color run")
    n_esc = cap.count(b"\x1b")
    if n_esc:
        idx = cap.find(b"\x1b")
        failures.append(
            f"captured {n_esc} ESC (0x1B) byte(s) in a --no-color run "
            f"(first at byte {idx}, context {cap[max(0, idx - 8) : idx + 8]!r})"
        )
    return failures


def pre_feature_capture() -> bytes:
    """A task-4.3-reverted build: full-screen escapes present, no OSC-12/112."""
    out = bytearray()
    out += b"\x1b[?1049h"  # enter alternate screen
    out += b"\x1b[8;24r"  # scroll region
    out += b"\x1b[1;1H"  # cursor position
    out += b"USER:\r\nHi\r\n"
    out += b"\x1b[1 q"  # block cursor shape, but NO cursor colour set
    out += b"COBOTRON:\r\nHello.\r\n"
    out += b"\x1b[r\x1b[?1049l\x1b[0 q"  # teardown, but NO cursor colour reset
    return bytes(out)


def run_model(extra_args: list[str]) -> tuple[bytes, int | None]:
    m = ModelPty(
        [BIN, "--weights", WEIGHTS, "--tokenizer", TOKENIZER, *extra_args],
        rows=ROWS,
        cols=COLS,
    )
    rc = None
    try:
        m.wait_count(b"USER:", 1)
        m.send(PROMPT + b"\n")
        m.wait_count(b"USER:", 2)
        m.send(b"exit\n")
        rc = m.wait_exit()
        cap = m.capture
    finally:
        m.close()
    return cap, rc


def main() -> None:
    failures: list[str] = []
    infos: list[str] = []

    # Prove-it-bites: the colour-on set/reset assertions must fail on a capture
    # with the cursor-colour wiring absent (the task-4.3-reverted build).
    neg_failures = check_cursor_colour_on(pre_feature_capture())
    if not neg_failures:
        failures.append(
            "prove-it-bites: the cursor-colour set/reset assertions did NOT "
            "fail on a capture with the task-4.3 wiring reverted"
        )
    else:
        infos.append(
            "prove-it-bites: a capture missing the OSC-12/OSC-112 bytes correctly failed"
        )

    # Colour-on run (R10.5).
    cap_on, rc_on = run_model(["--theme", "green", "--max-tokens", "6"])
    infos.append(
        f"colour-on: exit={rc_on}, {len(cap_on)} bytes, "
        f"set idx={cap_on.find(CURSOR_SET)}, reset idx={cap_on.rfind(CURSOR_RESET)}"
    )
    if rc_on != 0:
        failures.append(f"colour-on run did not exit cleanly on `exit` (exit={rc_on})")
    if cap_on.count(b"USER:") < 2:
        failures.append("colour-on: fewer than two USER: prompts (watchdog or early exit)")
    failures.extend(check_cursor_colour_on(cap_on))

    # No-colour run (R10.6).
    cap_off, rc_off = run_model(["--no-color", "--max-tokens", "6"])
    infos.append(
        f"no-colour: exit={rc_off}, {len(cap_off)} bytes, ESC count={cap_off.count(b'\x1b')}"
    )
    if rc_off != 0:
        failures.append(f"no-colour run did not exit cleanly on `exit` (exit={rc_off})")
    if cap_off.count(b"USER:") < 2:
        failures.append("no-colour: fewer than two USER: prompts (watchdog or early exit)")
    failures.extend(check_cursor_colour_off(cap_off))

    report_and_exit("M8C-CURSOR-COLOUR", failures, infos)


if __name__ == "__main__":
    main()
